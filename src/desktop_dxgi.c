#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int x, y, w, h, valid;
    ULONGLONG retry;
    ID3D11Device *device;
    ID3D11DeviceContext *context;
    IDXGIOutputDuplication *dup;
    ID3D11Texture2D *staging;
} Duplication;

static void release_device(Duplication *d) {
    if (d->staging) ID3D11Texture2D_Release(d->staging);
    if (d->dup) IDXGIOutputDuplication_Release(d->dup);
    if (d->context) ID3D11DeviceContext_Release(d->context);
    if (d->device) ID3D11Device_Release(d->device);
    *d = (Duplication){0};
}

void eco_dxgi_close(Duplication *d) {
    if (d) release_device(d);
    free(d);
}

static int start_output(Duplication *d, IDXGIAdapter *adapter, IDXGIOutput *output) {
    IDXGIOutput1 *out = NULL;
    if (FAILED(IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput1, (void **)&out))) return 0;
    HRESULT hr = D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, NULL, 0,
                                   D3D11_SDK_VERSION, &d->device, NULL, &d->context);
    if (SUCCEEDED(hr)) hr = IDXGIOutput1_DuplicateOutput(out, (IUnknown *)d->device, &d->dup);
    IDXGIOutput1_Release(out);
    if (FAILED(hr)) return 0;
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = d->w;
    desc.Height = d->h;
    desc.ArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    return SUCCEEDED(ID3D11Device_CreateTexture2D(d->device, &desc, NULL, &d->staging));
}

static int find_output(Duplication *d) {
    IDXGIFactory1 *factory = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory))) return 0;
    IDXGIAdapter *adapter;
    int found = 0;
    for (UINT i = 0; !found && SUCCEEDED(IDXGIFactory1_EnumAdapters(factory, i, &adapter)); ++i) {
        IDXGIOutput *out;
        for (UINT j = 0; SUCCEEDED(IDXGIAdapter_EnumOutputs(adapter, j, &out)); ++j) {
            DXGI_OUTPUT_DESC desc;
            if (SUCCEEDED(IDXGIOutput_GetDesc(out, &desc)) && desc.AttachedToDesktop &&
                desc.Rotation == DXGI_MODE_ROTATION_IDENTITY && desc.DesktopCoordinates.left == d->x &&
                desc.DesktopCoordinates.top == d->y && desc.DesktopCoordinates.right == d->x + d->w &&
                desc.DesktopCoordinates.bottom == d->y + d->h) {
                found = start_output(d, adapter, out);
                IDXGIOutput_Release(out);
                break;
            }
            IDXGIOutput_Release(out);
        }
        IDXGIAdapter_Release(adapter);
    }
    IDXGIFactory1_Release(factory);
    return found;
}

// Reuse the last cursor-free staging image when Windows reports no damage.
int eco_dxgi_grab(Duplication **slot, int x, int y, int w, int h, unsigned char *pixels) {
    if (!*slot) *slot = calloc(1, sizeof(Duplication));
    Duplication *d = *slot;
    if (!d || GetTickCount64() < d->retry) return 0;
    if (!d->dup || d->x != x || d->y != y || d->w != w || d->h != h) {
        release_device(d);
        d->x = x; d->y = y; d->w = w; d->h = h;
        if (!find_output(d)) goto fail;
    }
    DXGI_OUTDUPL_FRAME_INFO info;
    IDXGIResource *resource = NULL;
    HRESULT hr = IDXGIOutputDuplication_AcquireNextFrame(d->dup, 0, &info, &resource);
    if (SUCCEEDED(hr)) {
        ID3D11Texture2D *texture = NULL;
        hr = IDXGIResource_QueryInterface(resource, &IID_ID3D11Texture2D, (void **)&texture);
        if (SUCCEEDED(hr)) {
            ID3D11DeviceContext_CopyResource(d->context, (ID3D11Resource *)d->staging, (ID3D11Resource *)texture);
            ID3D11Texture2D_Release(texture);
            d->valid = 1;
        }
        IDXGIResource_Release(resource);
        IDXGIOutputDuplication_ReleaseFrame(d->dup);
        if (FAILED(hr)) goto fail;
    } else if (hr != DXGI_ERROR_WAIT_TIMEOUT) goto fail;
    if (!d->valid) return 0;
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(d->context, (ID3D11Resource *)d->staging, 0,
                                        D3D11_MAP_READ, 0, &mapped))) goto fail;
    for (int row = 0; row < h; ++row)
        memcpy(pixels + (size_t)row*w*4, (char *)mapped.pData + (size_t)row*mapped.RowPitch, (size_t)w*4);
    ID3D11DeviceContext_Unmap(d->context, (ID3D11Resource *)d->staging, 0);
    return 1;
fail:
    release_device(d);
    d->retry = GetTickCount64() + 2000;
    return 0;
}
