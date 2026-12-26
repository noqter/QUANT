use crate::engine::{Job, Result, err, run, tool};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::AtomicBool,
};

const OFFICE: &[&str] = &[
    "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "rtf",
];

/// What can be done with a file, by its extension.
pub fn options(ext: &str, en: bool) -> Vec<(String, String)> {
    let list: &[[&str; 3]] = match ext {
        "pdf" => &[
            ["pdf-png", "Stránky jako obrázky", "Pages to images"],
            ["ocr-pdf", "Přečíst text ze skenu", "Read text from a scan"],
            ["compress-pdf", "Zmenšit PDF", "Make the PDF smaller"],
        ],
        _ => &[["to-pdf", "Převést do PDF", "Convert to PDF"]],
    };
    list.iter()
        .map(|[key, cs, name]| (key.to_string(), if en { name } else { cs }.to_string()))
        .collect()
}

/// The text for errors which start with "paper-".
pub fn explain(en: bool, e: &str) -> Option<&'static str> {
    let (cs, text) = match e {
        "paper-office" => (
            "Tohle potřebuje LibreOffice. Je zdarma na libreoffice.org.",
            "This needs LibreOffice. Get it free at libreoffice.org.",
        ),
        "paper-gs" => (
            if cfg!(target_os = "macos") {
                "Tohle potřebuje Ghostscript. Nainstaluj ho příkazem brew install ghostscript."
            } else {
                "Tohle potřebuje Ghostscript. Je zdarma na ghostscript.com."
            },
            if cfg!(target_os = "macos") {
                "This needs Ghostscript. Install it with brew install ghostscript."
            } else {
                "This needs Ghostscript. Get it free at ghostscript.com."
            },
        ),
        "paper-poppler" => (
            "Nainstaluj balíček poppler-utils (na Archu poppler).",
            "Install the poppler-utils package (poppler on Arch).",
        ),
        "paper-tesseract" => (
            "Nainstaluj balíček tesseract-ocr (na Archu tesseract).",
            "Install the tesseract-ocr package (tesseract on Arch).",
        ),
        "paper-language" => (
            "Ve Windows chybí jazyk pro čtení textu. Přidej ho v Nastavení > Čas a jazyk.",
            "Windows has no language for reading text. Add one in Settings > Time & language.",
        ),
        "paper-open" => (
            "PDF nejde otevřít. Může být poškozené nebo zamčené heslem.",
            "This PDF can't be opened. It may be damaged or have a password.",
        ),
        "paper-small" => (
            "Tohle PDF už menší nebude.",
            "This PDF can't get any smaller.",
        ),
        "paper-wrong" => (
            "Tahle akce pro tenhle soubor nejde.",
            "This action doesn't work with this file.",
        ),
        _ => return None,
    };
    Some(if en { text } else { cs })
}

/// Finds a program next to QUANT, in PATH or in its usual Windows folder.
fn command(name: &str, missing: &str) -> Result<Command> {
    let file = format!("{name}{}", std::env::consts::EXE_SUFFIX);
    let mut places = vec![tool(&file)];
    let path = std::env::var_os("PATH").unwrap_or_default();
    places.extend(std::env::split_paths(&path).map(|d| d.join(&file)));
    if cfg!(target_os = "macos") {
        places.push(PathBuf::from("/Applications/LibreOffice.app/Contents/MacOS").join(&file));
    }
    for root in ["ProgramFiles", "ProgramFiles(x86)"].iter().filter_map(std::env::var_os) {
        let root = PathBuf::from(root);
        places.push(root.join("LibreOffice/program").join(&file));
        let versions = fs::read_dir(root.join("gs")).into_iter().flatten().flatten();
        places.extend(versions.map(|v| v.path().join("bin").join(&file)));
    }
    let found = places.into_iter().find(|p| p.is_file());
    found.map(Command::new).ok_or_else(|| missing.into())
}

fn file_url(path: &Path) -> String {
    let text = path.to_string_lossy().replace('\\', "/");
    let mut url = String::from("file:///");
    for b in text.trim_start_matches('/').bytes() {
        if b.is_ascii_alphanumeric() || b"/:.-_~".contains(&b) {
            url.push(b as char);
        } else {
            url.push_str(&format!("%{b:02X}"));
        }
    }
    url
}

/// The result is one file, or a folder when a PDF has a file for every page.
pub fn process(job: &Job, dir: &Path, stem: &str, cancel: &AtomicBool) -> Result<PathBuf> {
    let src = Path::new(&job.source);
    let ext = src.extension().unwrap_or_default().to_string_lossy().to_ascii_lowercase();
    match (job.option.as_str(), ext.as_str()) {
        ("to-pdf", "pdf") => Err("paper-wrong".into()),
        ("to-pdf", e) if OFFICE.contains(&e) => {
            let out = dir.join("office");
            // An own profile, or an open LibreOffice window would take the job over.
            let profile = file_url(&std::env::temp_dir().join("quant-libreoffice"));
            let mut cmd = command("soffice", "paper-office")?;
            cmd.arg(format!("-env:UserInstallation={profile}"))
                .args(["--headless", "--convert-to", "pdf", "--outdir"])
                .arg(&out)
                .arg(src);
            run(cmd, dir, cancel)?;
            let made = fs::read_dir(&out).into_iter().flatten().flatten().next();
            let dest = dir.join(format!("{stem}.pdf"));
            fs::rename(made.ok_or("paper-wrong")?.path(), &dest).map_err(err)?;
            Ok(dest)
        }
        ("to-pdf", _) => {
            let job = Job {
                kind: "mega".into(),
                source: job.source.clone(),
                option: "pdf:high".into(),
            };
            crate::mega::convert(&job, dir, stem, cancel)
        }
        ("pdf-png", "pdf") => {
            let out = dir.join("pages");
            fs::create_dir(&out).map_err(err)?;
            pages::images(src, &out, stem, dir, cancel)?;
            Ok(out)
        }
        ("ocr-pdf", "pdf") => {
            let text = pages::text(src, dir, cancel)?
                .iter()
                .enumerate()
                .map(|(i, page)| format!("--- {} ---\n{}\n", i + 1, page.trim()))
                .collect::<Vec<_>>()
                .join("\n");
            let dest = dir.join(format!("{stem} - OCR.txt"));
            fs::write(&dest, text).map_err(err)?;
            Ok(dest)
        }
        ("compress-pdf", "pdf") => {
            // Ghostscript reads % in the output name as a page number.
            let small = dir.join("small.pdf");
            let mut cmd = command(if cfg!(windows) { "gswin64c" } else { "gs" }, "paper-gs")?;
            cmd.args(["-q", "-sDEVICE=pdfwrite", "-dPDFSETTINGS=/ebook", "-dNOPAUSE", "-dBATCH", "-dSAFER"])
                .arg("-sOutputFile=small.pdf")
                .arg(src)
                .current_dir(dir);
            run(cmd, dir, cancel)?;
            let size = |p: &Path| fs::metadata(p).map(|m| m.len()).map_err(err);
            if size(&small)? >= size(src)? {
                return Err("paper-small".into());
            }
            let dest = dir.join(format!("{stem} - small.pdf"));
            fs::rename(small, &dest).map_err(err)?;
            Ok(dest)
        }
        _ => Err("paper-wrong".into()),
    }
}

/// Windows can draw PDF pages and read text on its own.
#[cfg(windows)]
mod pages {
    use super::*;
    use crate::engine::check;
    use windows::{
        Data::Pdf::{PdfDocument, PdfPageRenderOptions},
        Graphics::Imaging::BitmapDecoder,
        Media::Ocr::OcrEngine,
        Storage::{
            StorageFile,
            Streams::{DataReader, InMemoryRandomAccessStream},
        },
        core::HSTRING,
    };

    fn open(src: &Path) -> windows::core::Result<PdfDocument> {
        let file = StorageFile::GetFileFromPathAsync(&HSTRING::from(src.as_os_str()))?.join()?;
        PdfDocument::LoadFromFileAsync(&file)?.join()
    }
    fn draw(pdf: &PdfDocument, i: u32) -> windows::core::Result<InMemoryRandomAccessStream> {
        let page = pdf.GetPage(i)?;
        let size = page.Size()?;
        let scale = 2400. / size.Width.max(size.Height).max(1.);
        let options = PdfPageRenderOptions::new()?;
        options.SetDestinationWidth((size.Width * scale).max(1.) as u32)?;
        options.SetDestinationHeight((size.Height * scale).max(1.) as u32)?;
        let stream = InMemoryRandomAccessStream::new()?;
        page.RenderWithOptionsToStreamAsync(&stream, &options)?.join()?;
        Ok(stream)
    }
    fn bytes(stream: &InMemoryRandomAccessStream) -> windows::core::Result<Vec<u8>> {
        let mut data = vec![0; stream.Size()? as usize];
        let reader = DataReader::CreateDataReader(&stream.GetInputStreamAt(0)?)?;
        reader.LoadAsync(data.len() as u32)?.join()?;
        reader.ReadBytes(&mut data)?;
        Ok(data)
    }
    fn read(engine: &OcrEngine, stream: &InMemoryRandomAccessStream) -> windows::core::Result<String> {
        let decoder = BitmapDecoder::CreateAsync(stream)?.join()?;
        let bitmap = decoder.GetSoftwareBitmapAsync()?.join()?;
        let lines = engine.RecognizeAsync(&bitmap)?.join()?.Lines()?;
        let mut text = Vec::new();
        for i in 0..lines.Size()? {
            text.push(lines.GetAt(i)?.Text()?.to_string());
        }
        Ok(text.join("\n"))
    }
    pub fn images(src: &Path, out: &Path, stem: &str, _: &Path, cancel: &AtomicBool) -> Result<()> {
        let pdf = open(src).map_err(|_| "paper-open")?;
        let count = pdf.PageCount().map_err(err)?;
        let digits = count.to_string().len();
        for i in 0..count {
            check(cancel)?;
            let data = draw(&pdf, i).and_then(|s| bytes(&s)).map_err(err)?;
            let name = format!("{stem} - page-{:0digits$}.png", i + 1);
            fs::write(out.join(name), data).map_err(err)?;
        }
        Ok(())
    }
    pub fn text(src: &Path, _: &Path, cancel: &AtomicBool) -> Result<Vec<String>> {
        let engine = OcrEngine::TryCreateFromUserProfileLanguages().map_err(|_| "paper-language")?;
        let pdf = open(src).map_err(|_| "paper-open")?;
        (0..pdf.PageCount().map_err(err)?)
            .map(|i| {
                check(cancel)?;
                draw(&pdf, i).and_then(|s| read(&engine, &s)).map_err(err)
            })
            .collect()
    }
}

/// macOS can draw PDF pages and read text on its own.
#[cfg(target_os = "macos")]
mod pages {
    use super::*;
    use crate::{engine::check, mac};

    fn draw(src: &Path, i: u32) -> Result<image::RgbaImage> {
        mac::pdf_draw(src, i, 2400).ok_or_else(|| "paper-open".into())
    }
    pub fn images(src: &Path, out: &Path, stem: &str, _dir: &Path, cancel: &AtomicBool) -> Result<()> {
        let count = mac::pdf_pages(src).ok_or("paper-open")?;
        let digits = count.to_string().len();
        for i in 0..count {
            check(cancel)?;
            let name = format!("{stem} - page-{:0digits$}.png", i + 1);
            draw(src, i)?.save(out.join(name)).map_err(err)?;
        }
        Ok(())
    }
    pub fn text(src: &Path, _dir: &Path, cancel: &AtomicBool) -> Result<Vec<String>> {
        (0..mac::pdf_pages(src).ok_or("paper-open")?)
            .map(|i| {
                check(cancel)?;
                mac::ocr(&draw(src, i)?, "auto")
            })
            .collect()
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
mod pages {
    use super::*;

    pub fn images(src: &Path, out: &Path, stem: &str, dir: &Path, cancel: &AtomicBool) -> Result<()> {
        let mut cmd = command("pdftoppm", "paper-poppler")?;
        cmd.args(["-png", "-scale-to", "2400"])
            .arg(src)
            .arg(out.join(format!("{stem} - page")));
        run(cmd, dir, cancel)
    }
    pub fn text(src: &Path, dir: &Path, cancel: &AtomicBool) -> Result<Vec<String>> {
        // Read every installed language, English alone would lose accents.
        let list = command("tesseract", "paper-tesseract")?.arg("--list-langs").output().map_err(err)?;
        let langs = String::from_utf8_lossy(&list.stdout)
            .lines()
            .skip(1)
            .filter(|l| *l != "osd" && !l.contains('/'))
            .collect::<Vec<_>>()
            .join("+");
        let out = dir.join("scan");
        fs::create_dir(&out).map_err(err)?;
        images(src, &out, "scan", dir, cancel)?;
        let mut files: Vec<_> = fs::read_dir(&out).map_err(err)?.flatten().map(|e| e.path()).collect();
        files.sort();
        files
            .iter()
            .map(|page| {
                let mut cmd = command("tesseract", "paper-tesseract")?;
                cmd.arg(page).arg(page.with_extension("")).env("OMP_THREAD_LIMIT", "1");
                if !langs.is_empty() {
                    cmd.args(["-l", &langs]);
                }
                run(cmd, dir, cancel)?;
                fs::read_to_string(page.with_extension("txt")).map_err(err)
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A PDF with one line of text on every page.
    fn sample(path: &Path, pages: &[&str]) {
        let kids: String = (0..pages.len()).map(|i| format!("{} 0 R ", 4 + i * 2)).collect();
        let mut parts = vec![
            "<</Type/Catalog/Pages 2 0 R>>".to_string(),
            format!("<</Type/Pages/Count {}/Kids[{kids}]>>", pages.len()),
            "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>".to_string(),
        ];
        for (i, text) in pages.iter().enumerate() {
            let draw = format!("BT /F1 48 Tf 60 400 Td ({text}) Tj ET");
            parts.push(format!("<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Resources<</Font<</F1 3 0 R>>>>/Contents {} 0 R>>", 5 + i * 2));
            parts.push(format!("<</Length {}>>stream\n{draw}\nendstream", draw.len()));
        }
        let mut pdf = String::from("%PDF-1.4\n");
        let mut table = String::new();
        for (i, part) in parts.iter().enumerate() {
            table += &format!("{:010} 00000 n \n", pdf.len());
            pdf += &format!("{} 0 obj\n{part}\nendobj\n", i + 1);
        }
        let start = pdf.len();
        let n = parts.len() + 1;
        pdf += &format!("xref\n0 {n}\n0000000000 65535 f \n{table}trailer<</Size {n}/Root 1 0 R>>\nstartxref\n{start}\n%%EOF\n");
        fs::write(path, pdf).unwrap();
    }
    fn go(src: &Path, option: &str, out: &Path) -> Result<Vec<PathBuf>> {
        let job = Job { kind: "paper".into(), source: src.display().to_string(), option: option.into() };
        let made = crate::engine::process_many(job, out, &AtomicBool::new(false));
        match &made {
            // QUANT_DOCS says that every program has to be there.
            Err(e) if e.starts_with("paper-") && std::env::var_os("QUANT_DOCS").is_some() => panic!("{e}"),
            Err(e) => assert!(explain(true, e).is_some(), "{e}"),
            Ok(_) => {}
        }
        made
    }
    #[test]
    fn pages_and_text() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("žluť 100%d.pdf");
        let words: Vec<String> = (1..=11).map(|i| format!("Number {}", 1000 + i)).collect();
        sample(&src, &words.iter().map(String::as_str).collect::<Vec<_>>());
        if let Ok(files) = go(&src, "pdf-png", d.path()) {
            assert_eq!(files.len(), 11);
            assert!(files[10].ends_with("Images/žluť 100%d - page-11.png"), "{files:?}");
            let page = image::open(&files[0]).unwrap();
            assert_eq!(page.height(), 2400);
        }
        if let Ok(files) = go(&src, "ocr-pdf", d.path()) {
            assert!(files[0].ends_with("Documents/žluť 100%d - OCR.txt"), "{files:?}");
            let text = fs::read_to_string(&files[0]).unwrap();
            assert!(text.find("1002").unwrap() < text.find("1011").unwrap(), "{text}");
        }
    }
    #[test]
    fn smaller_pdf() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("100%d.pdf");
        sample(&src, &["Small"]);
        // Unused bytes which Ghostscript drops.
        let mut pdf = fs::read_to_string(&src).unwrap();
        pdf = pdf.replacen("%PDF-1.4\n", &format!("%PDF-1.4\n%{}\n", "x".repeat(200_000)), 1);
        fs::write(&src, pdf).unwrap();
        if let Ok(files) = go(&src, "compress-pdf", d.path()) {
            assert!(files[0].ends_with("Documents/100%d - small.pdf"), "{files:?}");
            assert!(fs::metadata(&files[0]).unwrap().len() < 100_000);
        }
    }
    #[test]
    fn office_files_with_the_same_name() {
        let d = tempfile::tempdir().unwrap();
        let mut made = Vec::new();
        for ext in ["rtf", "doc"] {
            let src = d.path().join(format!("Účet 1.{ext}"));
            fs::write(&src, r"{\rtf1\ansi Hello}").unwrap();
            made.extend(go(&src, "to-pdf", d.path()).unwrap_or_default());
        }
        made.dedup();
        assert!(made.is_empty() || made.len() == 2, "{made:?}");
        assert!(made.iter().all(|p| fs::read(p).unwrap().starts_with(b"%PDF")));
    }
    #[test]
    fn wrong_actions() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("a.png");
        fs::write(&src, "x").unwrap();
        let job = Job { kind: "paper".into(), source: src.display().to_string(), option: "ocr-pdf".into() };
        let made = process(&job, d.path(), "a", &AtomicBool::new(false));
        assert_eq!(made.unwrap_err(), "paper-wrong");
        assert_eq!(file_url(Path::new("C:\\a b\\ž")), "file:///C:/a%20b/%C5%BE");
        assert_eq!(options("pdf", true).len(), 3);
    }
}
