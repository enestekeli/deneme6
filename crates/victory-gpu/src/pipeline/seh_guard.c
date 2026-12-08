/* Native-only SEH: no Rust callback frames are crossed by the exception. */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>

static LONG compiler_fault(DWORD code, DWORD *fault) {
    switch (code) {
    case EXCEPTION_ACCESS_VIOLATION:
    case EXCEPTION_IN_PAGE_ERROR:
    case EXCEPTION_ILLEGAL_INSTRUCTION:
    case EXCEPTION_PRIV_INSTRUCTION:
    case EXCEPTION_INT_DIVIDE_BY_ZERO:
    case EXCEPTION_ARRAY_BOUNDS_EXCEEDED:
    case EXCEPTION_DATATYPE_MISALIGNMENT:
    case 0xE06D7363u:
        *fault = code;
        return EXCEPTION_EXECUTE_HANDLER;
    default:
        return EXCEPTION_CONTINUE_SEARCH;
    }
}

#define GUARDED(name, devtype, dtype, call) \
HRESULT name(void *device, const void *desc, const GUID *iid, void **out, DWORD *fault) { \
    *fault = 0; \
    *out = NULL; \
    __try { return call((devtype *)device, (const dtype *)desc, iid, out); } \
    __except (compiler_fault(GetExceptionCode(), fault)) { \
        *out = NULL; \
        return E_FAIL; \
    } \
}

GUARDED(victory_guard_compute, ID3D12Device, D3D12_COMPUTE_PIPELINE_STATE_DESC, ID3D12Device_CreateComputePipelineState)
GUARDED(victory_guard_graphics, ID3D12Device, D3D12_GRAPHICS_PIPELINE_STATE_DESC, ID3D12Device_CreateGraphicsPipelineState)
GUARDED(victory_guard_stream, ID3D12Device2, D3D12_PIPELINE_STATE_STREAM_DESC, ID3D12Device2_CreatePipelineState)

/* Deterministic test of the native exception boundary, no GPU required. */
DWORD victory_guard_test(void) {
    DWORD fault = 0;
    __try {
        RaiseException(EXCEPTION_ILLEGAL_INSTRUCTION, 0, 0, NULL);
    }
    __except (compiler_fault(GetExceptionCode(), &fault)) {
        return fault;
    }
    return 0;
}
