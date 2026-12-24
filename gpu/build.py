"""Build the optional unvr GPU renderer with UCRT64 or Linux g++."""
import ctypes as ct
import os
from pathlib import Path
import subprocess
import tempfile

here = Path(__file__).resolve().parent
cuda = Path(os.environ.get("CUDA_PATH", "/usr/local/cuda"))
windows = os.name == "nt"
if windows:
    os.environ["PATH"] = str(cuda / "bin") + os.pathsep + os.environ["PATH"]
    dll_dir = os.add_dll_directory(str(cuda / "bin"))
    lib = ct.CDLL(str(next((cuda / "bin").glob("nvrtc64_*.dll"))))
    driver = str(cuda / "lib/x64/cuda.lib")
else:
    lib = ct.CDLL(str(cuda / "lib64/libnvrtc.so"))
    driver = "-lcuda"


def check(status):
    if status:
        raise RuntimeError(f"NVRTC error {status}")


# Embed portable PTX so the installed helper needs only the NVIDIA driver.
program = ct.c_void_p()
check(lib.nvrtcCreateProgram(ct.byref(program), (here / "project.cu").read_bytes(),
                             b"project.cu", 0, None, None))
options = (ct.c_char_p * 1)(b"--std=c++14")
status = lib.nvrtcCompileProgram(program, len(options), options)
size = ct.c_size_t()
if status:
    check(lib.nvrtcGetProgramLogSize(program, ct.byref(size)))
    log = ct.create_string_buffer(size.value)
    check(lib.nvrtcGetProgramLog(program, log))
    print(log.value.decode())
    check(status)
check(lib.nvrtcGetPTXSize(program, ct.byref(size)))
ptx = ct.create_string_buffer(size.value)
check(lib.nvrtcGetPTX(program, ptx))
check(lib.nvrtcDestroyProgram(ct.byref(program)))
with tempfile.TemporaryDirectory() as tmp:
    Path(tmp, "kernel.h").write_bytes(b'R"ptx(' + ptx.value + b')ptx"')
    out = here / ("unvr-gpu.exe" if windows else "unvr-gpu")
    subprocess.run(["g++", "-O3", "-std=c++17", "-Wall", "-I", tmp,
                    "-I", str(cuda / "include"), str(here / "render.cpp"),
                    driver, "-lavformat", "-lavcodec", "-lavutil", "-o", str(out)],
                   check=True)
