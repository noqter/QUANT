// Capture and encode for clips and recordings. A monitor comes from DXGI
// desktop duplication, a window from Windows.Graphics.Capture. The GPU video
// processor converts and scales to NV12, then NVENC or a Media Foundation
// H.264 encoder compresses it. All resources stay on the capture thread.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <wrl/client.h>
#include <d3d11_4.h>
#include <dxgi1_6.h>
#include <d3dcompiler.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <mftransform.h>
#include <codecapi.h>
#include <strmif.h>
#include <algorithm>
#include <cmath>
#include <deque>
#include <memory>
#include <utility>
#include <vector>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include "nvEncodeAPI.h"
using Microsoft::WRL::ComPtr;
namespace wgc = winrt::Windows::Graphics::Capture;
namespace wdx = winrt::Windows::Graphics::DirectX;

static void check(HRESULT hr) { if (FAILED(hr)) throw static_cast<int>(hr); }
// Distinguish temporary desktop access loss (lock screen, session switch)
// from an encoder or window capture permission failure.
static void checkDesktop(HRESULT hr) {
    if (hr == E_ACCESSDENIED || hr == DXGI_ERROR_ACCESS_DENIED ||
        hr == DXGI_ERROR_SESSION_DISCONNECTED) throw -10001;
    check(hr);
}
static void enc(NVENCSTATUS status) { if (status != NV_ENC_SUCCESS) throw -1000-static_cast<int>(status); }

// `monitor` counts like EnumDisplayMonitors, the same list the app shows.
struct Params {
    unsigned monitor;
    unsigned long long window;
    unsigned fps, mbps, height;
    int cursor, test, codec, preset, full, hdr;
};
enum Codec { AUTO = 0, NV_H264 = 1, NV_HEVC = 2, MF_HARDWARE = 3, MF_SOFTWARE = 4 };
struct Packet { std::vector<unsigned char> bytes; long long ts = 0; bool key = false; };

// The output of a monitor and the GPU that drives it, which may not be the default GPU.
static void findOutput(unsigned index, ComPtr<IDXGIAdapter1>& adapter, ComPtr<IDXGIOutput>& out) {
    std::vector<HMONITOR> monitors;
    EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR m, HDC, RECT*, LPARAM list) -> BOOL {
        reinterpret_cast<std::vector<HMONITOR>*>(list)->push_back(m);
        return TRUE;
    }, reinterpret_cast<LPARAM>(&monitors));
    // A new factory also knows about changes since the last capture.
    ComPtr<IDXGIFactory1> factory; check(CreateDXGIFactory1(IID_PPV_ARGS(&factory)));
    if (index < monitors.size())
        for (UINT a = 0; SUCCEEDED(factory->EnumAdapters1(a, adapter.ReleaseAndGetAddressOf())); a++)
            for (UINT o = 0; SUCCEEDED(adapter->EnumOutputs(o, out.ReleaseAndGetAddressOf())); o++) {
                DXGI_OUTPUT_DESC d{};
                if (SUCCEEDED(out->GetDesc(&d)) && d.Monitor == monitors[index]) return;
            }
    // Not there during a display change. The capture tries again.
    throw static_cast<int>(DXGI_ERROR_NOT_FOUND);
}
// Brightness of SDR white on an HDR monitor in scRGB units (1 = 80 nits). 0 when the monitor is not in HDR.
static float hdrWhite(HMONITOR monitor) {
    // An older factory keeps reporting the state from before HDR was switched.
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return 0;
    bool hdr = false;
    ComPtr<IDXGIAdapter1> adapter;
    for (UINT a = 0; !hdr && SUCCEEDED(factory->EnumAdapters1(a, adapter.ReleaseAndGetAddressOf())); a++) {
        ComPtr<IDXGIOutput> out;
        for (UINT o = 0; SUCCEEDED(adapter->EnumOutputs(o, out.ReleaseAndGetAddressOf())); o++) {
            ComPtr<IDXGIOutput6> out6; DXGI_OUTPUT_DESC1 d{};
            if (SUCCEEDED(out.As(&out6)) && SUCCEEDED(out6->GetDesc1(&d)) && d.Monitor == monitor)
                hdr = d.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
        }
    }
    if (!hdr) return 0;
    MONITORINFOEXW info{}; info.cbSize = sizeof(info);
    UINT32 np = 0, nm = 0;
    if (GetMonitorInfoW(monitor, &info) && !GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np, &nm)) {
        std::vector<DISPLAYCONFIG_PATH_INFO> paths(np); std::vector<DISPLAYCONFIG_MODE_INFO> modes(nm);
        if (!QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths.data(), &nm, modes.data(), nullptr)) for (UINT32 i = 0; i < np; i++) {
            DISPLAYCONFIG_SOURCE_DEVICE_NAME name{};
            name.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, sizeof(name), paths[i].sourceInfo.adapterId, paths[i].sourceInfo.id};
            if (DisplayConfigGetDeviceInfo(&name.header) || wcscmp(name.viewGdiDeviceName, info.szDevice)) continue;
            DISPLAYCONFIG_SDR_WHITE_LEVEL level{};
            level.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL, sizeof(level), paths[i].targetInfo.adapterId, paths[i].targetInfo.id};
            if (!DisplayConfigGetDeviceInfo(&level.header) && level.SDRWhiteLevel) return level.SDRWhiteLevel / 1000.f;
        }
    }
    return 2.5f; // 200 nits, close to the Windows default
}
// Linear scRGB from an HDR desktop to the SDR picture the encoder expects.
// Colours up to 80 % of SDR white stay exact, brighter ones are compressed
// instead of clipped, so highlights keep their detail.
struct ToneMap {
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    ComPtr<ID3D11Buffer> scale;
    ToneMap(ID3D11Device* device, float white) {
        static const char code[] = R"(
Texture2D<float4> screen : register(t0);
cbuffer Settings : register(b0) { float scale; };
float4 vs(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }
float4 ps(float4 p : SV_Position) : SV_Target {
    float3 c = max(screen.Load(int3(p.xy, 0)).rgb * scale, 0);
    float m = max(c.r, max(c.g, c.b));
    if (m > 0.8) { float x = (m - 0.8) / 0.2; c *= (0.8 + 0.2 * x / (1 + x)) / m; }
    return float4(c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055, 1);
})";
        HMODULE dll = LoadLibraryExW(L"d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        auto compile = dll ? reinterpret_cast<pD3DCompile>(GetProcAddress(dll, "D3DCompile")) : nullptr;
        if (!compile) throw -7;
        ComPtr<ID3DBlob> v, p;
        check(compile(code, sizeof(code) - 1, nullptr, nullptr, nullptr, "vs", "vs_4_0", 0, 0, &v, nullptr));
        check(compile(code, sizeof(code) - 1, nullptr, nullptr, nullptr, "ps", "ps_4_0", 0, 0, &p, nullptr));
        check(device->CreateVertexShader(v->GetBufferPointer(), v->GetBufferSize(), nullptr, &vs));
        check(device->CreatePixelShader(p->GetBufferPointer(), p->GetBufferSize(), nullptr, &ps));
        const float data[4] = {1 / white};
        D3D11_BUFFER_DESC b{sizeof(data), D3D11_USAGE_IMMUTABLE, D3D11_BIND_CONSTANT_BUFFER};
        D3D11_SUBRESOURCE_DATA init{data};
        check(device->CreateBuffer(&b, &init, &scale));
    }
    void draw(ID3D11Device* device, ID3D11DeviceContext* context, ID3D11Texture2D* from, ID3D11Texture2D* to, unsigned w, unsigned h) {
        ComPtr<ID3D11ShaderResourceView> in; check(device->CreateShaderResourceView(from, nullptr, &in));
        ComPtr<ID3D11RenderTargetView> out; check(device->CreateRenderTargetView(to, nullptr, &out));
        const D3D11_VIEWPORT view{0, 0, float(w), float(h), 0, 1};
        context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        context->VSSetShader(vs.Get(), nullptr, 0); context->PSSetShader(ps.Get(), nullptr, 0);
        context->PSSetConstantBuffers(0, 1, scale.GetAddressOf());
        context->RSSetViewports(1, &view);
        context->PSSetShaderResources(0, 1, in.GetAddressOf());
        context->OMSetRenderTargets(1, out.GetAddressOf(), nullptr);
        context->Draw(3, 0);
        ID3D11ShaderResourceView* none = nullptr;
        context->PSSetShaderResources(0, 1, &none);
        context->OMSetRenderTargets(0, nullptr, nullptr);
    }
};

struct Encoder {
    virtual ~Encoder() {}
    virtual void encode(ID3D11Texture2D* frame, long long ts, bool key, std::deque<Packet>& out) = 0;
};

struct Nvenc : Encoder {
    HMODULE dll = nullptr;
    NV_ENCODE_API_FUNCTION_LIST api{};
    void* session = nullptr;
    NV_ENC_OUTPUT_PTR output = nullptr;
    std::vector<std::pair<ID3D11Texture2D*, NV_ENC_REGISTERED_PTR>> registered;
    unsigned width, height, index = 0;
    // Full colour: NVENC converts RGB input to 4:4:4, so thin coloured text keeps its edges.
    bool full;
    // Delegate so a failed capabilities check or initialization also runs
    // the destructor before trying the fallback encoder.
    Nvenc(unsigned w, unsigned h, bool full) : width(w), height(h), full(full) {}
    Nvenc(ID3D11Device* device, unsigned w, unsigned h, unsigned fps, unsigned mbps, bool hevc, int speed, bool full)
        : Nvenc(w, h, full) {
        dll = LoadLibraryExW(L"nvEncodeAPI64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!dll) throw -4;
        using Create = NVENCSTATUS(NVENCAPI*)(NV_ENCODE_API_FUNCTION_LIST*);
        auto create = reinterpret_cast<Create>(GetProcAddress(dll, "NvEncodeAPICreateInstance"));
        if (!create) throw -5;
        api.version = NV_ENCODE_API_FUNCTION_LIST_VER; enc(create(&api));
        NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS open{};
        open.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
        open.apiVersion = NVENCAPI_VERSION; open.device = device; open.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
        enc(api.nvEncOpenEncodeSessionEx(&open, &session));
        const GUID codec = hevc ? NV_ENC_CODEC_HEVC_GUID : NV_ENC_CODEC_H264_GUID;
        if (full) {
            NV_ENC_CAPS_PARAM caps{}; caps.version = NV_ENC_CAPS_PARAM_VER;
            caps.capsToQuery = NV_ENC_CAPS_SUPPORT_YUV444_ENCODE;
            int yes = 0;
            enc(api.nvEncGetEncodeCaps(session, codec, &caps, &yes));
            if (!yes) throw -9;
        }
        // Measured on a GTX 1660 SUPER with 1080p60 gameplay at 12 Mb/s, load of
        // the video encoder: P3 13.6 %, P1 9.4 %, P1 light 7.6 %, P6 28 %. P1 loses
        // 0.002 SSIM against P3, the light profile 0.013.
        // Keep 4:4:4 off P6 as it already needs RGB conversion.
        const bool quality = speed == 2 && !full;
        const bool light = speed == 0 && !full;
        const GUID preset = speed < 2 ? NV_ENC_PRESET_P1_GUID : quality ? NV_ENC_PRESET_P6_GUID : NV_ENC_PRESET_P3_GUID;
        const auto tuning = quality ? NV_ENC_TUNING_INFO_HIGH_QUALITY : NV_ENC_TUNING_INFO_LOW_LATENCY;
        NV_ENC_PRESET_CONFIG config{}; config.version = NV_ENC_PRESET_CONFIG_VER;
        config.presetCfg.version = NV_ENC_CONFIG_VER;
        enc(api.nvEncGetEncodePresetConfigEx(session, codec, preset, tuning, &config));
        auto& cfg = config.presetCfg;
        cfg.gopLength = NVENC_INFINITE_GOPLENGTH; cfg.frameIntervalP = 1;
        cfg.rcParams.rateControlMode = NV_ENC_PARAMS_RC_VBR;
        cfg.rcParams.averageBitRate = mbps * 1000000;
        cfg.rcParams.maxBitRate = std::min(mbps * 2, 200u) * 1000000;
        cfg.rcParams.enableLookahead = 0; cfg.rcParams.zeroReorderDelay = 1;
        cfg.rcParams.multiPass = NV_ENC_MULTI_PASS_DISABLED;
        cfg.rcParams.enableTemporalAQ = 0;
        cfg.rcParams.enableAQ = 0; cfg.rcParams.aqStrength = 0;
        // The video processor writes BT.709 limited range. Say so in the stream.
        auto vui = [](auto& v) {
            v.videoSignalTypePresentFlag = 1; v.videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
            v.videoFullRangeFlag = 0; v.colourDescriptionPresentFlag = 1;
            v.colourPrimaries = NV_ENC_VUI_COLOR_PRIMARIES_BT709;
            v.transferCharacteristics = NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
            v.colourMatrix = NV_ENC_VUI_MATRIX_COEFFS_BT709;
        };
        if (hevc) {
            cfg.encodeCodecConfig.hevcConfig.repeatSPSPPS = 1;
            cfg.encodeCodecConfig.hevcConfig.idrPeriod = NVENC_INFINITE_GOPLENGTH;
            vui(cfg.encodeCodecConfig.hevcConfig.hevcVUIParameters);
            if (full) { cfg.encodeCodecConfig.hevcConfig.chromaFormatIDC = 3; cfg.profileGUID = NV_ENC_HEVC_PROFILE_FREXT_GUID; }
        } else {
            cfg.encodeCodecConfig.h264Config.repeatSPSPPS = 1;
            cfg.encodeCodecConfig.h264Config.idrPeriod = NVENC_INFINITE_GOPLENGTH;
            if (light) {
                cfg.encodeCodecConfig.h264Config.adaptiveTransformMode = NV_ENC_H264_ADAPTIVE_TRANSFORM_DISABLE;
                cfg.encodeCodecConfig.h264Config.entropyCodingMode = NV_ENC_H264_ENTROPY_CODING_MODE_CAVLC;
                cfg.encodeCodecConfig.h264Config.maxNumRefFrames = 1;
            }
            vui(cfg.encodeCodecConfig.h264Config.h264VUIParameters);
            if (full) { cfg.encodeCodecConfig.h264Config.chromaFormatIDC = 3; cfg.profileGUID = NV_ENC_H264_PROFILE_HIGH_444_GUID; }
        }
        NV_ENC_INITIALIZE_PARAMS init{}; init.version = NV_ENC_INITIALIZE_PARAMS_VER;
        init.encodeGUID = codec; init.presetGUID = preset; init.tuningInfo = tuning;
        init.darWidth = init.encodeWidth = w; init.darHeight = init.encodeHeight = h;
        init.frameRateNum = fps; init.frameRateDen = 1; init.enablePTD = 1; init.encodeConfig = &cfg;
        enc(api.nvEncInitializeEncoder(session, &init));
        NV_ENC_CREATE_BITSTREAM_BUFFER bs{}; bs.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
        enc(api.nvEncCreateBitstreamBuffer(session, &bs)); output = bs.bitstreamBuffer;
    }
    ~Nvenc() {
        if (session) {
            for (auto& r : registered) api.nvEncUnregisterResource(session, r.second);
            if (output) api.nvEncDestroyBitstreamBuffer(session, output);
            api.nvEncDestroyEncoder(session);
        }
        if (dll) FreeLibrary(dll);
    }
    NV_ENC_REGISTERED_PTR resource(ID3D11Texture2D* texture) {
        for (auto& r : registered) if (r.first == texture) return r.second;
        NV_ENC_REGISTER_RESOURCE reg{}; reg.version = NV_ENC_REGISTER_RESOURCE_VER;
        reg.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX; reg.width = width; reg.height = height;
        reg.resourceToRegister = texture; reg.bufferFormat = full ? NV_ENC_BUFFER_FORMAT_ARGB : NV_ENC_BUFFER_FORMAT_NV12; reg.bufferUsage = NV_ENC_INPUT_IMAGE;
        enc(api.nvEncRegisterResource(session, &reg));
        registered.push_back({texture, reg.registeredResource});
        return reg.registeredResource;
    }
    void encode(ID3D11Texture2D* frame, long long ts, bool key, std::deque<Packet>& out) override {
        NV_ENC_MAP_INPUT_RESOURCE map{}; map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
        map.registeredResource = resource(frame); enc(api.nvEncMapInputResource(session, &map));
        NV_ENC_PIC_PARAMS pic{}; pic.version = NV_ENC_PIC_PARAMS_VER;
        pic.inputWidth = width; pic.inputHeight = height; pic.frameIdx = index++; pic.inputTimeStamp = ts;
        pic.inputBuffer = map.mappedResource; pic.bufferFmt = map.mappedBufferFmt;
        pic.outputBitstream = output; pic.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
        if (key) pic.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
        NV_ENC_LOCK_BITSTREAM lock{}; lock.version = NV_ENC_LOCK_BITSTREAM_VER; lock.outputBitstream = output;
        auto status = api.nvEncEncodePicture(session, &pic);
        if (status == NV_ENC_SUCCESS) status = api.nvEncLockBitstream(session, &lock);
        if (status == NV_ENC_SUCCESS) {
            const auto ptr = static_cast<unsigned char*>(lock.bitstreamBufferPtr);
            try {
                Packet p; p.bytes.assign(ptr, ptr + lock.bitstreamSizeInBytes); p.ts = ts; p.key = key;
                out.push_back(std::move(p));
            } catch (...) {
                api.nvEncUnlockBitstream(session, output); api.nvEncUnmapInputResource(session, map.mappedResource); throw;
            }
            status = api.nvEncUnlockBitstream(session, output);
        }
        enc(api.nvEncUnmapInputResource(session, map.mappedResource)); enc(status);
    }
};

// Any Media Foundation H.264 encoder: the GPU vendor's hardware MFT (AMD,
// Intel or NVIDIA) or the Windows software encoder.
struct MfEncoder : Encoder {
    ComPtr<IMFTransform> mft;
    ComPtr<IMFMediaEventGenerator> events;
    ComPtr<ICodecAPI> api;
    ComPtr<IMFDXGIDeviceManager> manager;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<ID3D11Texture2D> staging;
    std::vector<unsigned char> header;
    DWORD input = 0, output = 0, size = 0;
    bool async = false, d3d = false, provides = false;
    int demand = 0;
    unsigned width, height, fps;
    MfEncoder(ID3D11Device* device, LUID luid, bool hardware, unsigned w, unsigned h, unsigned rate, unsigned mbps, int speed)
        : width(w), height(h), fps(rate) {
        device->GetImmediateContext(&context);
        MFT_REGISTER_TYPE_INFO type{MFMediaType_Video, MFVideoFormat_H264};
        IMFActivate** list = nullptr; UINT32 count = 0;
        if (hardware) {
            ComPtr<IMFAttributes> filter; check(MFCreateAttributes(&filter, 1));
            check(filter->SetBlob(MFT_ENUM_ADAPTER_LUID, reinterpret_cast<UINT8*>(&luid), sizeof(luid)));
            check(MFTEnum2(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
                nullptr, &type, filter.Get(), &list, &count));
        } else {
            check(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
                nullptr, &type, &list, &count));
        }
        HRESULT hr = count ? list[0]->ActivateObject(IID_PPV_ARGS(&mft)) : MF_E_TOPO_CODEC_NOT_FOUND;
        for (UINT32 i = 0; i < count; i++) list[i]->Release();
        CoTaskMemFree(list);
        check(hr);
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft->GetAttributes(&attrs)) && attrs) {
            UINT32 v = 0;
            if (SUCCEEDED(attrs->GetUINT32(MF_TRANSFORM_ASYNC, &v)) && v) {
                async = true;
                check(attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE));
                check(mft.As(&events));
            }
            v = 0;
            d3d = SUCCEEDED(attrs->GetUINT32(MF_SA_D3D11_AWARE, &v)) && v;
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
        if (d3d) {
            UINT token = 0;
            check(MFCreateDXGIDeviceManager(&token, &manager));
            check(manager->ResetDevice(device, token));
            if (FAILED(mft->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, reinterpret_cast<ULONG_PTR>(manager.Get())))) {
                d3d = false; manager.Reset();
            }
        }
        if (mft->GetStreamIDs(1, &input, 1, &output) == E_NOTIMPL) input = output = 0;
        if (SUCCEEDED(mft.As(&api))) {
            auto set = [&](const GUID& key, VARTYPE vt, ULONG value) {
                VARIANT v{}; v.vt = vt;
                if (vt == VT_BOOL) v.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE; else v.ulVal = value;
                api->SetValue(&key, &v);
            };
            set(CODECAPI_AVEncCommonRateControlMode, VT_UI4, eAVEncCommonRateControlMode_UnconstrainedVBR);
            set(CODECAPI_AVEncCommonMeanBitRate, VT_UI4, mbps * 1000000);
            set(CODECAPI_AVLowLatencyMode, VT_BOOL, 1);
            set(CODECAPI_AVEncMPVDefaultBPictureCount, VT_UI4, 0);
            set(CODECAPI_AVEncMPVGOPSize, VT_UI4, rate);
            set(CODECAPI_AVEncCommonQualityVsSpeed, VT_UI4, speed == 0 ? 0 : speed == 2 ? 100 : 50);
        }
        auto video = [&](const GUID& subtype) {
            ComPtr<IMFMediaType> t; check(MFCreateMediaType(&t));
            check(t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
            check(t->SetGUID(MF_MT_SUBTYPE, subtype));
            check(MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, w, h));
            check(MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, rate, 1));
            check(MFSetAttributeRatio(t.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1));
            check(t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
            t->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
            t->SetUINT32(MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709);
            t->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
            t->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
            return t;
        };
        auto out = video(MFVideoFormat_H264);
        check(out->SetUINT32(MF_MT_AVG_BITRATE, mbps * 1000000));
        check(out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High));
        if (FAILED(mft->SetOutputType(output, out.Get(), 0))) {
            check(out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main));
            check(mft->SetOutputType(output, out.Get(), 0));
        }
        check(mft->SetInputType(input, video(MFVideoFormat_NV12).Get(), 0));
        info();
        check(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
        check(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0));
    }
    ~MfEncoder() {
        if (mft) {
            // AMD's encoder can wait forever in END_STREAMING while a frame is still inside.
            // Drop that frame, Shutdown below ends the stream.
            if (events) mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            else {
                mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
                mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            }
            if (d3d) mft->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
            if (events) {
                ComPtr<IMFShutdown> stop;
                if (SUCCEEDED(mft.As(&stop))) stop->Shutdown();
            }
        }
    }
    void info() {
        MFT_OUTPUT_STREAM_INFO s{};
        check(mft->GetOutputStreamInfo(output, &s));
        provides = (s.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
        size = std::max<DWORD>(s.cbSize, width * height * 3 / 2);
        ComPtr<IMFMediaType> t; UINT32 n = 0;
        if (SUCCEEDED(mft->GetOutputCurrentType(output, &t)) && SUCCEEDED(t->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &n)) && n) {
            header.resize(n);
            if (FAILED(t->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, header.data(), n, nullptr))) header.clear();
        }
    }
    static bool parameters(const std::vector<unsigned char>& b) {
        for (size_t i = 0; i + 3 < b.size(); i++)
            if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && (b[i + 3] & 31) == 7) return true;
        return false;
    }
    bool collect(std::deque<Packet>& out) {
        MFT_OUTPUT_DATA_BUFFER data{}; data.dwStreamID = output;
        ComPtr<IMFSample> own;
        if (!provides) {
            ComPtr<IMFMediaBuffer> buffer;
            check(MFCreateSample(&own)); check(MFCreateMemoryBuffer(size, &buffer)); check(own->AddBuffer(buffer.Get()));
            data.pSample = own.Get();
        }
        DWORD status = 0;
        HRESULT hr = mft->ProcessOutput(0, 1, &data, &status);
        if (data.pEvents) data.pEvents->Release();
        ComPtr<IMFSample> sample;
        if (provides) sample.Attach(data.pSample); else sample = own;
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return false;
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            ComPtr<IMFMediaType> t;
            check(mft->GetOutputAvailableType(output, 0, &t));
            check(mft->SetOutputType(output, t.Get(), 0));
            info();
            return true;
        }
        check(hr);
        ComPtr<IMFMediaBuffer> buffer; check(sample->ConvertToContiguousBuffer(&buffer));
        BYTE* ptr = nullptr; DWORD len = 0;
        check(buffer->Lock(&ptr, nullptr, &len));
        Packet p; p.bytes.assign(ptr, ptr + len);
        buffer->Unlock();
        sample->GetSampleTime(&p.ts);
        UINT32 clean = 0;
        p.key = SUCCEEDED(sample->GetUINT32(MFSampleExtension_CleanPoint, &clean)) && clean;
        if (header.empty()) info();
        if (p.key && !parameters(p.bytes)) p.bytes.insert(p.bytes.begin(), header.begin(), header.end());
        if (!p.bytes.empty()) out.push_back(std::move(p));
        return true;
    }
    void pump(bool wait, std::deque<Packet>& out) {
        const ULONGLONG start = GetTickCount64();
        for (;;) {
            ComPtr<IMFMediaEvent> e;
            HRESULT hr = events->GetEvent(MF_EVENT_FLAG_NO_WAIT, &e);
            if (hr == MF_E_NO_EVENTS_AVAILABLE) {
                if (!wait) return;
                // A driver that restarts, as when a game takes the screen, never answers.
                // Waiting without a limit would freeze the capture. A new one starts instead.
                if (GetTickCount64() - start > 3000) throw static_cast<int>(DXGI_ERROR_DEVICE_REMOVED);
                Sleep(1);
                continue;
            }
            check(hr);
            MediaEventType type = MEUnknown; check(e->GetType(&type));
            if (type == METransformNeedInput) {
                demand++;
                if (wait) return;
            } else if (type == METransformHaveOutput) {
                collect(out);
            }
        }
    }
    void encode(ID3D11Texture2D* frame, long long ts, bool key, std::deque<Packet>& out) override {
        ComPtr<IMFSample> sample; check(MFCreateSample(&sample));
        ComPtr<IMFMediaBuffer> buffer;
        if (d3d) {
            check(MFCreateDXGISurfaceBuffer(__uuidof(ID3D11Texture2D), frame, 0, FALSE, &buffer));
            ComPtr<IMF2DBuffer> plane; DWORD len = 0;
            if (SUCCEEDED(buffer.As(&plane)) && SUCCEEDED(plane->GetContiguousLength(&len))) buffer->SetCurrentLength(len);
        } else {
            ComPtr<ID3D11Device> device; context->GetDevice(&device);
            if (!staging) {
                D3D11_TEXTURE2D_DESC d{}; frame->GetDesc(&d);
                d.Usage = D3D11_USAGE_STAGING; d.BindFlags = 0; d.CPUAccessFlags = D3D11_CPU_ACCESS_READ; d.MiscFlags = 0;
                check(device->CreateTexture2D(&d, nullptr, &staging));
            }
            context->CopyResource(staging.Get(), frame);
            D3D11_MAPPED_SUBRESOURCE map{};
            check(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &map));
            const DWORD bytes = width * height * 3 / 2;
            HRESULT hr = MFCreateMemoryBuffer(bytes, &buffer);
            BYTE* dst = nullptr;
            if (SUCCEEDED(hr)) hr = buffer->Lock(&dst, nullptr, nullptr);
            if (SUCCEEDED(hr)) {
                auto src = static_cast<const BYTE*>(map.pData);
                for (unsigned y = 0; y < height * 3 / 2; y++) memcpy(dst + y * width, src + y * map.RowPitch, width);
                buffer->Unlock();
                buffer->SetCurrentLength(bytes);
            }
            context->Unmap(staging.Get(), 0);
            check(hr);
        }
        check(sample->AddBuffer(buffer.Get()));
        check(sample->SetSampleTime(ts));
        check(sample->SetSampleDuration(10000000LL / fps));
        if (key && api) {
            VARIANT v{}; v.vt = VT_UI4; v.ulVal = 1;
            api->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &v);
        }
        if (async) {
            while (demand == 0) pump(true, out);
            check(mft->ProcessInput(input, sample.Get(), 0));
            demand--;
            pump(false, out);
        } else {
            check(mft->ProcessInput(input, sample.Get(), 0));
            while (collect(out)) {}
        }
    }
};

struct Desktop {
    ComPtr<ID3D11Device> device;
    ComPtr<ID3D11DeviceContext> context;
    LUID luid{};
    bool com = false, mf = false;
    // Sources.
    ComPtr<IDXGIOutputDuplication> dup;
    RECT bounds{};
    HRESULT released = S_OK;
    // What the duplication was opened with, to open only that again.
    ComPtr<IDXGIOutput> output;
    RECT place{};
    float white = 0;
    int hdrTest = 0;
    // Recent reopens, whether to report one, and whether its first picture is due.
    ULONGLONG reopenedSince = 0;
    int reopens = 0;
    bool reopened = false, renew = false;
    HWND window = nullptr;
    // The captured monitor when it refuses duplication.
    HMONITOR screen = nullptr;
    wdx::Direct3D11::IDirect3DDevice runtime{nullptr};
    wgc::Direct3D11CaptureFramePool pool{nullptr};
    wgc::GraphicsCaptureSession session{nullptr};
    winrt::Windows::Graphics::SizeInt32 poolSize{};
    unsigned synthetic = 0;
    ComPtr<ID3D11Texture2D> source;
    unsigned sourceW = 0, sourceH = 0;
    bool cursor = false, have = false;
    // Set while the source is an HDR monitor.
    std::unique_ptr<ToneMap> tone;
    wdx::DirectXPixelFormat poolFormat = wdx::DirectXPixelFormat::B8G8R8A8UIntNormalized;
    unsigned index = 0;
    // GPU conversion to NV12, rotated through a few textures for MFTs that keep a frame.
    ComPtr<ID3D11VideoDevice> videoDevice;
    ComPtr<ID3D11VideoContext> video;
    ComPtr<ID3D11VideoProcessorEnumerator> formats;
    ComPtr<ID3D11VideoProcessor> processor;
    ComPtr<ID3D11VideoProcessorInputView> inputView;
    ComPtr<ID3D11Texture2D> nv12[4];
    ComPtr<ID3D11VideoProcessorOutputView> outputView[4];
    unsigned slot = 0, slots = 1, width = 0, height = 0, fps = 60;
    // Scaled RGB pictures for a 4:4:4 encode, NV12 otherwise.
    bool full = false, qualityScale = false;
    std::unique_ptr<Encoder> encoder;
    int codec = NV_H264;
    std::deque<Packet> packets;
    Packet current;
    // Only the small cursor rectangle needs a GDI-compatible surface.
    // The pointer is drawn into the source. `under` keeps the pixels it
    // covers, so a pointer move restores a small box instead of the frame.
    ComPtr<ID3D11Texture2D> patch, under;
    ComPtr<IDXGISurface1> surface;
    unsigned patchW = 0, patchH = 0;
    bool covered = false;
    LONG coverX = 0, coverY = 0, coverW = 0, coverH = 0;
    // A repeated frame reuses the last converted picture.
    bool converted = false;

    ~Desktop() {
        encoder.reset();
        if (session) session.Close();
        if (pool) pool.Close();
        session = nullptr; pool = nullptr; runtime = nullptr;
        if (mf) MFShutdown();
        if (com) CoUninitialize();
    }
    void sourceTexture() {
        D3D11_TEXTURE2D_DESC t{};
        t.Width = sourceW; t.Height = sourceH; t.MipLevels = 1; t.ArraySize = 1; t.SampleDesc.Count = 1;
        t.Format = DXGI_FORMAT_B8G8R8A8_UNORM; t.Usage = D3D11_USAGE_DEFAULT;
        t.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        source.Reset(); covered = false; converted = false;
        check(device->CreateTexture2D(&t, nullptr, &source));
    }
    void prepareVideo() {
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC desc{};
        desc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        desc.InputWidth = sourceW; desc.InputHeight = sourceH;
        desc.OutputWidth = width; desc.OutputHeight = height;
        desc.InputFrameRate = desc.OutputFrameRate = {fps, 1};
        desc.Usage = qualityScale && (width != sourceW || height != sourceH)
            ? D3D11_VIDEO_USAGE_OPTIMAL_QUALITY : D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
        inputView.Reset(); processor.Reset(); formats.Reset();
        for (auto& v : outputView) v.Reset();
        check(videoDevice->CreateVideoProcessorEnumerator(&desc, &formats));
        check(videoDevice->CreateVideoProcessor(formats.Get(), 0, &processor));
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in{}; in.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        check(videoDevice->CreateVideoProcessorInputView(source.Get(), formats.Get(), &in, &inputView));
        // NVENC locks its output and unmaps before returning. Only the
        // asynchronous Media Foundation path needs multiple surfaces.
        for (unsigned i = 0; i < slots; i++) {
            if (!nv12[i]) {
                D3D11_TEXTURE2D_DESC t{};
                t.Width = width; t.Height = height; t.MipLevels = 1; t.ArraySize = 1; t.SampleDesc.Count = 1;
                t.Format = full ? DXGI_FORMAT_B8G8R8A8_UNORM : DXGI_FORMAT_NV12; t.Usage = D3D11_USAGE_DEFAULT; t.BindFlags = D3D11_BIND_RENDER_TARGET;
                check(device->CreateTexture2D(&t, nullptr, &nv12[i]));
            }
            D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC out{}; out.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
            check(videoDevice->CreateVideoProcessorOutputView(nv12[i].Get(), formats.Get(), &out, &outputView[i]));
        }
        video->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
        video->VideoProcessorSetStreamFrameFormat(processor.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
        // sRGB desktop in, BT.709 studio range out. The default would be BT.601,
        // which players show with shifted colours for HD video.
        ComPtr<ID3D11VideoContext1> video1;
        if (SUCCEEDED(video.As(&video1))) {
            video1->VideoProcessorSetStreamColorSpace1(processor.Get(), 0, DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
            video1->VideoProcessorSetOutputColorSpace1(processor.Get(),
                full ? DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709 : DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709);
        } else {
            D3D11_VIDEO_PROCESSOR_COLOR_SPACE in{}, out{};
            out.YCbCr_Matrix = 1; out.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
            if (full) out = in;
            video->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &in);
            video->VideoProcessorSetOutputColorSpace(processor.Get(), &out);
        }
        // Keep the aspect ratio. A window resized after the start is letterboxed.
        const double scale = std::min(double(width) / sourceW, double(height) / sourceH);
        const LONG w = std::min<LONG>(width, LONG(sourceW * scale + 0.5)) & ~1;
        const LONG h = std::min<LONG>(height, LONG(sourceH * scale + 0.5)) & ~1;
        const LONG x = (LONG(width) - w) / 2 & ~1, y = (LONG(height) - h) / 2 & ~1;
        RECT from{0, 0, LONG(sourceW), LONG(sourceH)}, to{x, y, x + w, y + h}, all{0, 0, LONG(width), LONG(height)};
        video->VideoProcessorSetStreamSourceRect(processor.Get(), 0, TRUE, &from);
        video->VideoProcessorSetStreamDestRect(processor.Get(), 0, TRUE, &to);
        video->VideoProcessorSetOutputTargetRect(processor.Get(), TRUE, &all);
        D3D11_VIDEO_COLOR black{};
        if (full) black.RGBA = {0.f, 0.f, 0.f, 1.f}; else black.YCbCr = {0.0625f, 0.5f, 0.5f, 1.f};
        video->VideoProcessorSetOutputBackgroundColor(processor.Get(), !full, &black);
    }
    HRESULT duplicate() {
        ComPtr<IDXGIOutput5> out5;
        if (tone && SUCCEEDED(output.As(&out5))) {
            // Windows hands out the HDR picture only to a per-monitor aware thread.
            const auto before = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            const DXGI_FORMAT wanted[] = {DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM};
            const HRESULT hr = out5->DuplicateOutput1(device.Get(), 0, hdrTest ? 1 : 2, wanted, dup.ReleaseAndGetAddressOf());
            if (before) SetThreadDpiAwarenessContext(before);
            if (SUCCEEDED(hr)) return hr;
        }
        ComPtr<IDXGIOutput1> out1; check(output.As(&out1));
        return out1->DuplicateOutput(device.Get(), dup.ReleaseAndGetAddressOf());
    }
    // Windows ends a duplication whenever a game enters or leaves fullscreen or
    // the driver changes how it shows the desktop. If the monitor is still the
    // same, a new duplication is enough: a full restart also builds a new GPU
    // device and encoder, which can be felt on the whole PC and empties the clip
    // buffer. False leaves it to that restart, also when it happens again and again.
    bool reopen() {
        const ULONGLONG now = GetTickCount64();
        if (now - reopenedSince > 5000) { reopenedSince = now; reopens = 0; }
        if (++reopens > 3) return false;
        DXGI_OUTPUT_DESC d{}; MONITORINFO info{}; info.cbSize = sizeof(info);
        if (FAILED(output->GetDesc(&d)) || !GetMonitorInfoW(d.Monitor, &info) || !EqualRect(&info.rcMonitor, &place)) return false;
        if (!hdrTest && hdrWhite(d.Monitor) != white) return false;
        // Only one duplication may exist, so the lost one has to go first.
        dup.Reset();
        HRESULT hr = duplicate();
        // Windows refuses for a moment while it is still switching.
        for (int i = 0; i < 4 && hr == E_ACCESSDENIED; i++) { Sleep(50); hr = duplicate(); }
        if (FAILED(hr)) return false;
        DXGI_OUTDUPL_DESC mode{}; dup->GetDesc(&mode);
        if (mode.ModeDesc.Width != sourceW || mode.ModeDesc.Height != sourceH ||
            (mode.Rotation != DXGI_MODE_ROTATION_IDENTITY && mode.Rotation != DXGI_MODE_ROTATION_UNSPECIFIED)) return false;
        released = S_OK;
        return renew = reopened = true;
    }
    void open(const Params& p) {
        // C++/WinRT keeps capture factories for the whole process. Without this the
        // last CoUninitialize unloads them and the next window capture crashes.
        static CO_MTA_USAGE_COOKIE keep{};
        static const HRESULT kept = CoIncrementMTAUsage(&keep); (void)kept;
        com = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
        check(MFStartup(MF_VERSION, MFSTARTUP_LITE)); mf = true;
        // Duplication works only on the GPU that drives the monitor.
        ComPtr<IDXGIAdapter1> owner; ComPtr<IDXGIOutput> out;
        if (p.test <= 0 && !p.window) findOutput(p.monitor, owner, out);
        check(D3D11CreateDevice(owner.Get(), owner ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE, nullptr,
            D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, nullptr, 0, D3D11_SDK_VERSION,
            &device, nullptr, &context));
        ComPtr<ID3D10Multithread> guard;
        if (SUCCEEDED(context.As(&guard))) guard->SetMultithreadProtected(TRUE);
        ComPtr<IDXGIDevice> dx; check(device.As(&dx));
        ComPtr<IDXGIAdapter> adapter; check(dx->GetAdapter(&adapter));
        DXGI_ADAPTER_DESC ad{}; check(adapter->GetDesc(&ad)); luid = ad.AdapterLuid;
        cursor = p.cursor != 0; fps = p.fps;
        // Tests force the HDR path: a picture 2.5 times brighter, or an SDR desktop read as scRGB.
        const auto hdr = [&](HMONITOR m) {
            white = p.hdr ? (p.test ? 2.5f : 1.f) : hdrWhite(m);
            if (white > 0) tone = std::make_unique<ToneMap>(device.Get(), white);
        };
        // Window capture also serves a monitor that refuses duplication.
        const auto capture = [&](HWND target, HMONITOR monitor) {
            auto interop = winrt::get_activation_factory<wgc::GraphicsCaptureItem, IGraphicsCaptureItemInterop>();
            wgc::GraphicsCaptureItem item{nullptr};
            const auto id = winrt::guid_of<wgc::GraphicsCaptureItem>();
            check(target ? interop->CreateForWindow(target, id, winrt::put_abi(item))
                         : interop->CreateForMonitor(monitor, id, winrt::put_abi(item)));
            winrt::com_ptr<::IInspectable> inspectable;
            check(CreateDirect3D11DeviceFromDXGIDevice(dx.Get(), inspectable.put()));
            runtime = inspectable.as<wdx::Direct3D11::IDirect3DDevice>();
            poolSize = item.Size();
            if (poolSize.Width < 2 || poolSize.Height < 2) throw -8;
            if (tone) poolFormat = wdx::DirectXPixelFormat::R16G16B16A16Float;
            pool = wgc::Direct3D11CaptureFramePool::CreateFreeThreaded(runtime, poolFormat, 2, poolSize);
            session = pool.CreateCaptureSession(item);
            try { session.IsCursorCaptureEnabled(cursor); } catch (...) {}
            try { session.IsBorderRequired(false); } catch (...) {}
            session.StartCapture();
            sourceW = unsigned(poolSize.Width) & ~1u; sourceH = unsigned(poolSize.Height) & ~1u;
        };
        if (p.test > 0) {
            synthetic = 1;
            if (p.hdr) hdr(nullptr);
            sourceW = unsigned(p.test) & ~1u; sourceH = unsigned(p.test) * 9 / 16 & ~1u;
        } else if (p.window) {
            window = reinterpret_cast<HWND>(p.window);
            if (!IsWindow(window)) throw -8;
            hdr(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST));
            capture(window, nullptr);
        } else {
            DXGI_OUTPUT_DESC d{}; check(out->GetDesc(&d));
            if (!d.AttachedToDesktop || d.Rotation != DXGI_MODE_ROTATION_IDENTITY) throw -2;
            bounds = d.DesktopCoordinates;
            hdr(d.Monitor);
            output = out; hdrTest = p.hdr;
            MONITORINFO info{}; info.cbSize = sizeof(info);
            if (GetMonitorInfoW(d.Monitor, &info)) place = info.rcMonitor;
            const HRESULT hr = p.test ? DXGI_ERROR_UNSUPPORTED : duplicate();
            // Hybrid graphics may refuse for as long as a fullscreen game runs, and
            // other programs may hold all duplications. Trying again would not help.
            if (hr == DXGI_ERROR_UNSUPPORTED || hr == DXGI_ERROR_NOT_CURRENTLY_AVAILABLE) capture(nullptr, screen = d.Monitor);
            else checkDesktop(hr);
            if (dup) {
                // Real pixels. The desktop coordinates above can be scaled or already outdated.
                DXGI_OUTDUPL_DESC mode{}; dup->GetDesc(&mode);
                sourceW = mode.ModeDesc.Width; sourceH = mode.ModeDesc.Height;
            }
            if (!sourceW || !sourceH || sourceW % 2 || sourceH % 2 || sourceW > 8192 || sourceH > 8192) throw -3;
        }
        // Up to 1080p the height is a limit. 1440p and 4K are exact and scale up
        // on the GPU: YouTube gives those uploads a better codec and bitrate.
        width = sourceW; height = sourceH;
        if (p.height && (p.height < sourceH || p.height >= 1440)) {
            height = p.height & ~1u;
            width = unsigned(double(sourceW) * height / sourceH + 0.5) & ~1u;
        }
        if (width < 64 || height < 64 || width > 8192 || height > 8192) throw -3;
        sourceTexture();
        check(device.As(&videoDevice)); check(context.As(&video));
        qualityScale = p.preset == 2;
        if (p.full && (p.codec == AUTO || p.codec == NV_H264 || p.codec == NV_HEVC)) {
            full = true;
            try {
                // A fixed-size monitor already supplies the RGB texture NVENC needs.
                // Window capture can resize, so it always uses stable output slots.
                if (pool || width != sourceW || height != sourceH) prepareVideo();
                // HEVC: Windows decodes HEVC 4:4:4 with the HEVC extension, H.264 4:4:4 not at all.
                encoder = std::make_unique<Nvenc>(device.Get(), width, height, fps, p.mbps, true, p.preset, true);
                codec = NV_HEVC;
                return;
            } catch (...) {
                full = false;
                for (auto& v : outputView) v.Reset();
                for (auto& t : nv12) t.Reset();
            }
        }
        prepareVideo();
        std::vector<int> order;
        if (p.codec == AUTO) order = {NV_H264, MF_HARDWARE, MF_SOFTWARE};
        else order = {p.codec};
        int error = -1;
        for (int c : order) {
            try {
                if (c == NV_H264 || c == NV_HEVC)
                    encoder = std::make_unique<Nvenc>(device.Get(), width, height, fps, p.mbps, c == NV_HEVC, p.preset, false);
                else {
                    if (c == MF_HARDWARE && slots == 1) {
                        slots = 4;
                        prepareVideo();
                    }
                    encoder = std::make_unique<MfEncoder>(device.Get(), luid, c == MF_HARDWARE, width, height, fps, p.mbps, p.preset);
                }
                codec = c;
                return;
            } catch (int e) {
                error = e;
            } catch (...) {
                error = -1;
            }
        }
        throw error;
    }
    // Takes over a captured picture, HDR or not.
    void take(ID3D11Texture2D* from) {
        D3D11_TEXTURE2D_DESC desc{}; from->GetDesc(&desc);
        if (desc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT && tone) {
            tone->draw(device.Get(), context.Get(), from, source.Get(), sourceW, sourceH);
            return;
        }
        if (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM) throw -6;
        D3D11_BOX box{0, 0, 0, sourceW, sourceH, 1};
        context->CopySubresourceRegion(source.Get(), 0, 0, 0, 0, from, 0, &box);
    }
    void drawPointer(const CURSORINFO& ci) {
        ICONINFO icon{};
        if (!GetIconInfo(ci.hCursor, &icon)) return;
        BITMAP bitmap{};
        const bool ok = GetObjectW(icon.hbmColor ? icon.hbmColor : icon.hbmMask, sizeof(bitmap), &bitmap) != 0;
        DeleteObject(icon.hbmMask); if (icon.hbmColor) DeleteObject(icon.hbmColor);
        if (!ok) return;
        int w = bitmap.bmWidth, h = bitmap.bmHeight / (icon.hbmColor ? 1 : 2);
        int x = ci.ptScreenPos.x - bounds.left - int(icon.xHotspot);
        int y = ci.ptScreenPos.y - bounds.top - int(icon.yHotspot);
        int l = x < 0 ? 0 : x, t = y < 0 ? 0 : y, r = x + w, b = y + h;
        if (r > int(sourceW)) r = int(sourceW);
        if (b > int(sourceH)) b = int(sourceH);
        if (l >= r || t >= b) return;
        if (!patch || patchW != unsigned(w) || patchH != unsigned(h)) {
            surface.Reset(); patch.Reset(); under.Reset();
            D3D11_TEXTURE2D_DESC desc{}; source->GetDesc(&desc);
            desc.Width = patchW = w; desc.Height = patchH = h;
            check(device->CreateTexture2D(&desc, nullptr, &under));
            desc.MiscFlags = D3D11_RESOURCE_MISC_GDI_COMPATIBLE;
            check(device->CreateTexture2D(&desc, nullptr, &patch));
            check(patch.As(&surface));
        }
        D3D11_BOX src{UINT(l), UINT(t), 0, UINT(r), UINT(b), 1};
        context->CopySubresourceRegion(under.Get(), 0, 0, 0, 0, source.Get(), 0, &src);
        covered = true; coverX = l; coverY = t; coverW = r - l; coverH = b - t;
        context->CopySubresourceRegion(patch.Get(), 0, 0, 0, 0, source.Get(), 0, &src);
        HDC dc = nullptr; check(surface->GetDC(FALSE, &dc));
        DrawIconEx(dc, x - l, y - t, ci.hCursor, w, h, 0, nullptr, DI_NORMAL);
        check(surface->ReleaseDC(nullptr));
        D3D11_BOX area{0, 0, 0, UINT(r - l), UINT(b - t), 1};
        context->CopySubresourceRegion(source.Get(), 0, l, t, 0, patch.Get(), 0, &area);
    }
    void uncover() {
        if (!covered) return;
        D3D11_BOX box{0, 0, 0, UINT(coverW), UINT(coverH), 1};
        context->CopySubresourceRegion(source.Get(), 0, coverX, coverY, 0, under.Get(), 0, &box);
        covered = false;
    }
    // True when the source has a frame to encode. An unchanged source is
    // encoded again only for a requested keyframe or a constant frame rate.
    bool acquire(bool key, bool repeat) {
        if (synthetic) {
            ComPtr<ID3D11RenderTargetView> view; check(device->CreateRenderTargetView(source.Get(), nullptr, &view));
            const float color[] = {0.2f, 0.5f, (index % 30) / 30.f, 1.f};
            if (tone) {
                D3D11_TEXTURE2D_DESC t{}; source->GetDesc(&t); t.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
                ComPtr<ID3D11Texture2D> bright; check(device->CreateTexture2D(&t, nullptr, &bright));
                ComPtr<ID3D11RenderTargetView> target; check(device->CreateRenderTargetView(bright.Get(), nullptr, &target));
                float light[4] = {0, 0, 0, 1};
                for (int i = 0; i < 3; i++) light[i] = 2.5f * (color[i] <= 0.04045f ? color[i] / 12.92f : std::pow((color[i] + 0.055f) / 1.055f, 2.4f));
                context->ClearRenderTargetView(target.Get(), light);
                take(bright.Get());
            } else context->ClearRenderTargetView(view.Get(), color);
            if (cursor) {
                CURSORINFO ci{}; ci.cbSize = sizeof(ci);
                ci.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
                ci.ptScreenPos = {LONG(index % sourceW), LONG(sourceH - 10)};
                if (ci.hCursor) drawPointer(ci);
            }
            index++;
            converted = false;
            return have = true;
        }
        if (pool) {
            if (window && !IsWindow(window)) throw -8;
            auto frame = pool.TryGetNextFrame();
            if (!frame) {
                // An unplugged monitor only stops sending pictures.
                MONITORINFO info{}; info.cbSize = sizeof(info);
                if (screen && !GetMonitorInfoW(screen, &info)) throw static_cast<int>(DXGI_ERROR_ACCESS_LOST);
                return have && (key || repeat);
            }
            auto size = frame.ContentSize();
            ComPtr<ID3D11Texture2D> texture;
            auto access = frame.Surface().as<::Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess>();
            check(access->GetInterface(IID_PPV_ARGS(&texture)));
            D3D11_TEXTURE2D_DESC desc{}; texture->GetDesc(&desc);
            if (size.Width != poolSize.Width || size.Height != poolSize.Height) {
                poolSize = size;
                pool.Recreate(runtime, poolFormat, 2, size);
            }
            const unsigned w = std::min<unsigned>(std::max(size.Width, 2), desc.Width) & ~1u;
            const unsigned h = std::min<unsigned>(std::max(size.Height, 2), desc.Height) & ~1u;
            if (w != sourceW || h != sourceH) {
                sourceW = w; sourceH = h;
                sourceTexture();
                prepareVideo();
            }
            take(texture.Get());
            frame.Close();
            converted = false;
            return have = true;
        }
        DXGI_OUTDUPL_FRAME_INFO frame{};
        ComPtr<IDXGIResource> resource;
        // A display change may already show when the last frame was returned.
        HRESULT hr = released;
        if (SUCCEEDED(hr)) hr = dup->AcquireNextFrame(have && !renew ? 0 : 50, &frame, &resource);
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) return have && (key || repeat);
        if (hr == DXGI_ERROR_ACCESS_LOST && reopen()) return false;
        checkDesktop(hr);
        // Give the frame back as soon as it is copied. Windows collects new frames
        // only meanwhile, so releasing at the next tick lost every second one.
        struct Release {
            Desktop& d;
            ~Release() { d.released = d.dup->ReleaseFrame(); }
        } release{*this};
        // The first picture after reopening is complete, take it even if nothing moves.
        if (have && !renew && !frame.LastPresentTime.QuadPart) {
            if (!cursor || !frame.LastMouseUpdateTime.QuadPart) return key || repeat;
            uncover();
        } else {
            ComPtr<ID3D11Texture2D> texture; check(resource.As(&texture));
            D3D11_TEXTURE2D_DESC desc{}; texture->GetDesc(&desc);
            // The game changed the resolution after this capture was opened.
            if (desc.Width != sourceW || desc.Height != sourceH || (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM && !tone))
                throw static_cast<int>(DXGI_ERROR_ACCESS_LOST);
            take(texture.Get());
            covered = false; renew = false;
            have = true;
        }
        converted = false;
        if (cursor) {
            CURSORINFO ci{}; ci.cbSize = sizeof(ci);
            if (GetCursorInfo(&ci) && ci.flags == CURSOR_SHOWING && PtInRect(&bounds, ci.ptScreenPos)) drawPointer(ci);
        }
        return true;
    }
    void encode(bool key, long long ts) {
        if (full && !processor) {
            encoder->encode(source.Get(), ts, key, packets);
            return;
        }
        // An unchanged source reuses the last converted picture without a new blit.
        if (!converted) {
            slot = (slot + 1) % slots;
            D3D11_VIDEO_PROCESSOR_STREAM stream{}; stream.Enable = TRUE; stream.pInputSurface = inputView.Get();
            check(video->VideoProcessorBlt(processor.Get(), outputView[slot].Get(), 0, 1, &stream));
            converted = true;
        }
        encoder->encode(nv12[slot].Get(), ts, key, packets);
    }
};

// codec gets 0x100 added when the stream is 4:4:4.
extern "C" int vx_open(const Params* p, Desktop** result, unsigned* w, unsigned* h, int* codec) noexcept {
    try {
        auto d = std::make_unique<Desktop>(); d->open(*p);
        *w = d->width; *h = d->height; *codec = d->codec | (d->full ? 0x100 : 0); *result = d.release(); return 0;
    } catch (int e) { return e; } catch (winrt::hresult_error const& e) { return int32_t(e.code()); } catch (...) { return -1; }
}
// 1 when a frame was submitted, 0 when the source is unchanged. Flags: bit 0
// forces a keyframe, bit 1 repeats an unchanged source for a constant rate.
// 2 when the monitor had to be opened again, with nothing submitted yet.
extern "C" int vx_frame(Desktop* d, int flags, long long ts) noexcept {
    try {
        if (!d->acquire((flags & 1) != 0, (flags & 2) != 0)) return std::exchange(d->reopened, false) ? 2 : 0;
        d->encode((flags & 1) != 0, ts);
        return 1;
    } catch (int e) { return e; } catch (winrt::hresult_error const& e) { return int32_t(e.code()); } catch (...) { return -1; }
}
// Encoded access units in decode order. The pointer stays valid until the next call.
extern "C" int vx_packet(Desktop* d, const unsigned char** ptr, unsigned* len, long long* ts, int* key) noexcept {
    if (d->packets.empty()) return 0;
    d->current = std::move(d->packets.front());
    d->packets.pop_front();
    *ptr = d->current.bytes.data(); *len = unsigned(d->current.bytes.size());
    *ts = d->current.ts; *key = d->current.key;
    return 1;
}
extern "C" void vx_close(Desktop* d) noexcept { delete d; }
