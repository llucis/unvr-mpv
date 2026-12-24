// Project the visible rect directly from NVDEC's NV12 planes to NVENC's.
// Coordinate conventions and cubic interpolation match FFmpeg vf_v360.
struct View {
    float sy, cy, sp, cp, sr, cr, scale;
    int stereo, right, sg, width, height;
};

__device__ float cubic(float a, float b, float c, float d, float t) {
    // Lagrange polynomial through samples at -1, 0, 1 and 2.
    return b + t * ((c-b) + (t-1) * ((c-2*b+a)*0.5f +
           (t+1)*(d-3*c+3*b-a)/6.f));
}

extern "C" __global__ void project(unsigned char *src, int stride, int sw, int sh,
                                   unsigned char *dst, int pitch, int step, View v) {
    int x = blockIdx.x*blockDim.x + threadIdx.x;
    int y = blockIdx.y*blockDim.y + threadIdx.y;
    if (x >= v.width/step || y >= v.height/step) return;
    // The 4:2:0 center crop starts on an even luma coordinate.
    int left = ((1920-v.width)/2) & ~1;
    int top = ((1080-v.height)/2) & ~1;
    float u = (left + (x+0.5f)*step - 960)*v.scale;
    float w = (top + (y+0.5f)*step - 540)*v.scale;
    float z = v.sg ? 0.5f*(1-u*u-w*w) : 1.f;
    // Roll, then pitch, then yaw (column vectors).
    float rx = u*v.cr - w*v.sr, ry = w*v.cr + u*v.sr;
    float py = ry*v.cp - z*v.sp, pz = z*v.cp + ry*v.sp;
    float ax = rx*v.cy + pz*v.sy, az = pz*v.cy - rx*v.sy;
    float lon = atan2f(ax,az)*0.31830988618f;
    float lat = atan2f(py,sqrtf(ax*ax+az*az))*0.31830988618f;
    sw /= step;
    sh /= step;
    if (v.stereo) sh /= 2;
    else sw /= 2;
    if (v.right) {
        if (!v.stereo) src += sw*step;
        else lon = -lon;
    }
    float sx = (0.5f+lon)*(sw-1), sy = (0.5f+lat)*(sh-1);
    int ix = (int)floorf(sx), iy = (int)floorf(sy);
    for (int ch=0; ch<step; ch++) {
        float rows[4];
        #pragma unroll
        for (int j=0; j<4; j++) {
            auto row = src + min(sh-1,max(0,iy+j-1))*stride + ch;
            rows[j] = cubic(row[min(sw-1,max(0,ix-1))*step],
                            row[min(sw-1,max(0,ix))*step],
                            row[min(sw-1,max(0,ix+1))*step],
                            row[min(sw-1,max(0,ix+2))*step],sx-ix);
        }
        float val = cubic(rows[0],rows[1],rows[2],rows[3],sy-iy);
        dst[y*pitch+x*step+ch] = (unsigned char)fminf(255.f,fmaxf(0.f,val));
    }
}
