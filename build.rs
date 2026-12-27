fn main() {
    println!("cargo:rerun-if-changed=src/native/desktop.cpp");
    println!("cargo:rerun-if-changed=src/native/surface.cpp");
    println!("cargo:rerun-if-changed=src/native/pulse.cpp");
    println!("cargo:rerun-if-changed=src/native/limiter.cpp");
    println!("cargo:rerun-if-changed=src/native/nvEncodeAPI.h");
    println!("cargo:rerun-if-changed=src/macos/native");
    println!("cargo:rerun-if-changed=ui");
    #[cfg(target_os = "macos")]
    macos();
    #[cfg(windows)]
    {
        let mut build = cc::Build::new();
        build
            .cpp(true)
            .file("src/native/desktop.cpp")
            .file("src/native/surface.cpp")
            .file("src/native/pulse.cpp")
            .file("src/native/limiter.cpp")
            .flag_if_supported("/utf-8")
            .flag_if_supported("/std:c++20")
            .flag_if_supported("/EHsc")
            .flag_if_supported("/bigobj");
        // C++/WinRT headers for Windows.Graphics.Capture ship with the Windows SDK.
        let kits = std::path::Path::new(r"C:\Program Files (x86)\Windows Kits\10\Include");
        let mut versions: Vec<_> = std::fs::read_dir(kits)
            .map(|d| d.flatten().map(|e| e.path()).collect())
            .unwrap_or_default();
        versions.sort();
        if let Some(dir) = versions
            .into_iter()
            .rev()
            .map(|v| v.join("cppwinrt"))
            .find(|d| d.join(r"winrt\Windows.Graphics.Capture.h").exists())
        {
            build.include(dir);
        }
        build.compile("desktop");
        for lib in [
            "d3d11",
            "dxgi",
            "pdh",
            "advapi32",
            "iphlpapi",
            "ws2_32",
            "shell32",
            "uuid",
            "user32",
            "gdi32",
            "gdiplus",
            "ole32",
            "mfplat",
            "mfuuid",
            "strmiids",
            "windowsapp",
        ] {
            println!("cargo:rustc-link-lib={lib}");
        }
        winresource::WindowsResource::new()
            .set_icon("icon.ico")
            .set("ProductName", "QUANT")
            .set("FileDescription", "QUANT")
            .set("OriginalFilename", "QUANT.exe")
            .compile()
            .unwrap();
    }
}

#[cfg(target_os = "macos")]
fn macos() {
    let mut build = cc::Build::new();
    for name in ["system", "desktop", "input", "overlay", "capture", "audio", "player", "tools", "bar", "camera"] {
        build.file(format!("src/macos/native/{name}.mm"));
    }
    build
        .cpp(true)
        .std("c++20")
        .flag("-fobjc-arc")
        .flag("-mmacosx-version-min=14.4")
        .flag("-Wno-deprecated-declarations")
        .compile("quant_native");
    for name in [
        "Accelerate",
        "AppKit",
        "ApplicationServices",
        "AudioToolbox",
        "AVFoundation",
        "Carbon",
        "CoreAudio",
        "CoreGraphics",
        "CoreImage",
        "CoreMedia",
        "CoreVideo",
        "IOKit",
        "ImageIO",
        "Metal",
        "PDFKit",
        "QuartzCore",
        "ScreenCaptureKit",
        "VideoToolbox",
        "Vision",
    ] {
        println!("cargo:rustc-link-lib=framework={name}");
    }
}
