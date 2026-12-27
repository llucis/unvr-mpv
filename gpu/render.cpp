// Optional video-only backend. The Python wrapper muxes the original audio.
#include <cmath>
#include <iostream>
#include <vector>
#include <stdexcept>
#include <cuda.h>
extern "C" {
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext_cuda.h>
#include <libavutil/opt.h>
}

static const char ptx[] =
#include "kernel.h"
;

static void check(int code) {
    if (code >= 0) return;
    char message[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(code, message, sizeof message);
    throw std::runtime_error(message);
}

static void cudaCheck(CUresult code) {
    if (code == CUDA_SUCCESS) return;
    const char *message = nullptr;
    cuGetErrorString(code, &message);
    throw std::runtime_error(message ? message : "CUDA error");
}

struct View {
    float sy, cy, sp, cp, sr, cr, scale;
    int stereo, right, sg, width, height;
};

struct Motion {
    double start, end, origin, duration, a, b;
    int axis;
};

struct Camera {
    View v{};
    double angle[4];
    double start, stop;
    std::vector<Motion> commands;
    size_t first = 0;

    Camera() {
        std::cin >> start >> stop >> v.width >> v.height >> v.stereo >> v.right >> v.sg;
        for (double &a : angle) std::cin >> a;
        if (!std::cin || v.width <= 0 || v.width > 1920 || v.height <= 0 ||
            v.height > 1080 || (v.width|v.height)&1 || stop <= start)
            throw std::runtime_error("Invalid view");
        Motion m;
        while (std::cin >> m.start >> m.end >> m.axis >> m.a >> m.b >> m.origin >> m.duration) {
            if (m.axis < 0 || m.axis > 3 || m.duration <= 0)
                throw std::runtime_error("Invalid motion");
            commands.push_back(m);
        }
        if (commands.empty() || !std::cin.eof()) throw std::runtime_error("Invalid timeline");
    }

    View view() {
        constexpr double rad = 3.141592653589793 / 180;
        v.sy = sin(angle[0]*rad); v.cy = cos(angle[0]*rad);
        v.sp = sin(angle[1]*rad); v.cp = cos(angle[1]*rad);
        v.sr = sin(angle[2]*rad); v.cr = cos(angle[2]*rad);
        v.scale = tan(angle[3]*rad/(v.sg ? 4 : 2))/hypot(960.,540.);
        return v;
    }

    // sendcmd is downstream of v360, so the commands affect the next frame.
    void advance(double t) {
        while (first < commands.size() && commands[first].end <= t) ++first;
        for (size_t i=first; i<commands.size() && commands[i].start<=t; ++i) {
            const auto &m = commands[i];
            if (t<m.end) angle[m.axis] = m.a+(m.b-m.a)*(t-m.origin)/m.duration;
        }
    }
};

static AVPixelFormat selectCuda(AVCodecContext *, const AVPixelFormat *p) {
    for (; *p != AV_PIX_FMT_NONE; ++p)
        if (*p == AV_PIX_FMT_CUDA) return *p;
    return AV_PIX_FMT_NONE;
}

int main(int argc, char **argv) try {
    if (argc != 3) throw std::runtime_error("Expected input and temporary video paths");
    Camera camera;
    AVFormatContext *src = nullptr;
    check(avformat_open_input(&src,argv[1],nullptr,nullptr));
    check(avformat_find_stream_info(src,nullptr));
    const AVCodec *decoder = nullptr;
    int idx = av_find_best_stream(src,AVMEDIA_TYPE_VIDEO,-1,-1,&decoder,0);
    check(idx);
    auto stream = src->streams[idx];
    auto tb = stream->time_base;
    auto dec = avcodec_alloc_context3(decoder);
    check(avcodec_parameters_to_context(dec,stream->codecpar));
    // FFmpeg also reports full-range 8-bit HEVC as yuvj420p. NVDEC
    // delivers the same NV12 layout for both ranges.
    const bool fullRange = dec->pix_fmt == AV_PIX_FMT_YUVJ420P;
    if ((!fullRange && dec->pix_fmt != AV_PIX_FMT_YUV420P) || dec->width%4 || dec->height%4)
        throw std::runtime_error("Expected 8-bit 4:2:0 stereo video");
    AVBufferRef *device = nullptr;
    check(av_hwdevice_ctx_create(&device,AV_HWDEVICE_TYPE_CUDA,nullptr,nullptr,0));
    dec->hw_device_ctx = av_buffer_ref(device);
    dec->get_format = selectCuda;
    dec->pkt_timebase = tb;
    dec->thread_count = 1;
    check(avcodec_open2(dec,decoder,nullptr));
    auto hw = reinterpret_cast<AVHWDeviceContext *>(device->data);
    auto gpu = static_cast<AVCUDADeviceContext *>(hw->hwctx);
    cudaCheck(cuCtxPushCurrent(gpu->cuda_ctx));
    CUmodule module;
    CUfunction kernel;
    cudaCheck(cuModuleLoadData(&module,ptx));
    cudaCheck(cuModuleGetFunction(&kernel,module,"project"));

    auto codec = avcodec_find_encoder_by_name("h264_nvenc");
    if (!codec) throw std::runtime_error("NVENC unavailable");
    auto enc = avcodec_alloc_context3(codec);
    enc->width = camera.v.width;
    enc->height = camera.v.height;
    enc->pix_fmt = AV_PIX_FMT_CUDA;
    enc->time_base = tb;
    enc->framerate = av_guess_frame_rate(src,stream,nullptr);
    enc->sample_aspect_ratio = {1,1};
    enc->colorspace = dec->colorspace;
    enc->color_primaries = dec->color_primaries;
    enc->color_trc = dec->color_trc;
    enc->color_range = fullRange ? AVCOL_RANGE_JPEG : dec->color_range;
    enc->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    enc->hw_frames_ctx = av_hwframe_ctx_alloc(device);
    if (!enc->hw_frames_ctx) throw std::runtime_error("Cannot allocate frame pool");
    auto pool = reinterpret_cast<AVHWFramesContext *>(enc->hw_frames_ctx->data);
    pool->format = AV_PIX_FMT_CUDA;
    pool->sw_format = AV_PIX_FMT_NV12;
    pool->width = enc->width;
    pool->height = enc->height;
    check(av_hwframe_ctx_init(enc->hw_frames_ctx));
    enc->bit_rate = 0;
    enc->gop_size = 120;
    enc->max_b_frames = 2;
    check(av_opt_set(enc->priv_data,"preset","p4",0));
    check(av_opt_set(enc->priv_data,"rc","vbr",0));
    check(av_opt_set(enc->priv_data,"cq","17",0));
    check(avcodec_open2(enc,codec,nullptr));
    AVFormatContext *dst = nullptr;
    check(avformat_alloc_output_context2(&dst,nullptr,"mp4",argv[2]));
    auto video = avformat_new_stream(dst,nullptr);
    video->time_base = tb;
    video->avg_frame_rate = enc->framerate;
    check(avcodec_parameters_from_context(video->codecpar,enc));
    check(avio_open(&dst->pb,argv[2],AVIO_FLAG_WRITE));
    check(avformat_write_header(dst,nullptr));
    auto packet = av_packet_alloc(), coded = av_packet_alloc();
    auto frame = av_frame_alloc(), out = av_frame_alloc();
    auto encode = [&](AVFrame *picture) {
        check(avcodec_send_frame(enc,picture));
        while (true) {
            int status = avcodec_receive_packet(enc,coded);
            if (status == AVERROR(EAGAIN) || status == AVERROR_EOF) break;
            check(status);
            if (!coded->duration)
                coded->duration = av_rescale_q(1,av_inv_q(enc->framerate),tb);
            av_packet_rescale_ts(coded,tb,video->time_base);
            check(av_interleaved_write_frame(dst,coded));
        }
    };

    int64_t origin = src->start_time == AV_NOPTS_VALUE ? 0 :
        av_rescale_q(src->start_time,AV_TIME_BASE_Q,tb);
    int64_t start = origin + llround(camera.start/av_q2d(tb));
    if (camera.start>0) check(av_seek_frame(src,idx,start,AVSEEK_FLAG_BACKWARD));
    bool done = false;
    int count = 0;
    while (!done) {
        int status = av_read_frame(src,packet);
        bool flush = status == AVERROR_EOF;
        if (!flush) {
            check(status);
            if (packet->stream_index != idx) { av_packet_unref(packet); continue; }
        }
        check(avcodec_send_packet(dec,flush ? nullptr : packet));
        av_packet_unref(packet);
        while (true) {
            status = avcodec_receive_frame(dec,frame);
            if (status == AVERROR_EOF || status == AVERROR(EAGAIN)) break;
            check(status);
            auto pts = frame->best_effort_timestamp;
            if (pts == AV_NOPTS_VALUE || frame->format != AV_PIX_FMT_CUDA ||
                !frame->hw_frames_ctx ||
                reinterpret_cast<AVHWFramesContext *>(frame->hw_frames_ctx->data)->sw_format != AV_PIX_FMT_NV12)
                throw std::runtime_error("Unsupported decoded frame");
            if (pts < start) continue;
            double t = (pts-origin)*av_q2d(tb);
            if (t >= camera.stop) { done = true; break; }
            check(av_hwframe_get_buffer(enc->hw_frames_ctx,out,0));
            out->pts = pts-start;
            View view = camera.view();
            for (int p=0; p<2; ++p) {
                int step = p+1;
                void *args[] = {&frame->data[p],&frame->linesize[p],&frame->width,&frame->height,
                                &out->data[p],&out->linesize[p],&step,&view};
                cudaCheck(cuLaunchKernel(kernel,(view.width/step+31)/32,(view.height/step+7)/8,
                                         1,32,8,1,0,gpu->stream,args,nullptr));
            }
            cudaCheck(cuStreamSynchronize(gpu->stream));
            encode(out);
            av_frame_unref(out);
            camera.advance(t);
            ++count;
        }
        if (flush) break;
    }
    if (!count) throw std::runtime_error("No frames decoded");
    encode(nullptr);
    check(av_write_trailer(dst));
    check(avio_closep(&dst->pb));
    avformat_free_context(dst);
    avformat_close_input(&src);
    av_packet_free(&packet);
    av_packet_free(&coded);
    av_frame_free(&frame);
    av_frame_free(&out);
    avcodec_free_context(&enc);
    avcodec_free_context(&dec);
    cudaCheck(cuModuleUnload(module));
    cudaCheck(cuCtxPopCurrent(nullptr));
    av_buffer_unref(&device);
    std::cerr << "NVDEC -> CUDA -> NVENC: " << count << " frames\n";
    return 0;
} catch (const std::exception &error) {
    std::cerr << "unvr-gpu: " << error.what() << "\n";
    return 1;
}
