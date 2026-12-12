use flate2::read::DeflateDecoder;
use std::{
    collections::BTreeMap,
    env, fs,
    io::{self, Read},
    path::{Path, PathBuf},
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    println!("cargo:rustc-check-cfg=cfg(rhid_embedded_firmware)");
    println!("cargo:rerun-if-env-changed=RHID_FIRMWARE_ZIP");
    println!("cargo:rerun-if-env-changed=RHID_REQUIRE_EMBEDDED_FIRMWARE");

    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR")?);
    let zip_path = match env::var_os("RHID_FIRMWARE_ZIP") {
        Some(path) if !path.is_empty() => PathBuf::from(path),
        _ => manifest.join("../../dist/RHID-XIAO-ESP32S3.zip"),
    };
    println!("cargo:rerun-if-changed={}", zip_path.display());

    let required = env::var("RHID_REQUIRE_EMBEDDED_FIRMWARE")
        .map(|v| !v.is_empty() && v != "0")
        .unwrap_or(false);

    if !zip_path.is_file() {
        if required {
            return Err(format!(
                "缺少固件包 {}，无法生成包含内置固件的发布版本",
                zip_path.display()
            )
            .into());
        }
        return Ok(());
    }

    let entries = read_zip(&zip_path)?;
    let revision: u32 = String::from_utf8(
        entries
            .get("revision.txt")
            .ok_or("固件包缺少 revision.txt")?
            .clone(),
    )?
    .trim()
    .parse()?;
    let flash_args = String::from_utf8(
        entries
            .get("flash_args")
            .ok_or("固件包缺少 flash_args")?
            .clone(),
    )?;

    let out_dir = PathBuf::from(env::var("OUT_DIR")?);
    let fw_dir = out_dir.join("firmware");
    fs::create_dir_all(&fw_dir)?;

    let mut segments = Vec::new();
    for line in flash_args.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('-') {
            continue;
        }
        let mut parts = line.split_whitespace();
        let offset_str = parts.next().ok_or("flash_args 格式无效")?;
        let name = parts.next().ok_or("flash_args 缺少文件名")?;
        let offset = u32::from_str_radix(
            offset_str
                .strip_prefix("0x")
                .or_else(|| offset_str.strip_prefix("0X"))
                .ok_or("flash_args 地址必须为十六进制")?,
            16,
        )?;
        let bytes = entries
            .get(name)
            .ok_or_else(|| format!("固件包缺少镜像 {name}"))?;
        if bytes.is_empty() {
            return Err(format!("固件镜像 {name} 为空").into());
        }
        if matches!(offset, 0x0000 | 0x10000) && bytes[0] != 0xe9 {
            return Err(format!("固件镜像 {name} 头部魔数无效").into());
        }
        let safe_name = Path::new(name)
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| format!("无效的固件文件名 {name}"))?;
        fs::write(fw_dir.join(safe_name), bytes)?;
        segments.push((offset, safe_name.to_owned()));
    }

    if segments.is_empty() {
        return Err("flash_args 未包含任何固件分段".into());
    }

    let mut generated = format!("pub const REVISION: u32 = {revision};\n");
    generated.push_str("pub const SEGMENTS: &[(u32, &[u8])] = &[\n");
    for (offset, name) in segments {
        generated.push_str(&format!(
            "    (0x{offset:x}, include_bytes!(concat!(env!(\"OUT_DIR\"), \"/firmware/{name}\"))),\n"
        ));
    }
    generated.push_str("];\n");
    fs::write(out_dir.join("embedded_firmware.rs"), generated)?;
    println!("cargo:rustc-cfg=rhid_embedded_firmware");
    Ok(())
}

fn read_u16(data: &[u8], offset: usize) -> io::Result<u16> {
    let bytes: [u8; 2] = data
        .get(offset..offset + 2)
        .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "ZIP 数据截断"))?
        .try_into()
        .unwrap();
    Ok(u16::from_le_bytes(bytes))
}

fn read_u32(data: &[u8], offset: usize) -> io::Result<u32> {
    let bytes: [u8; 4] = data
        .get(offset..offset + 4)
        .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "ZIP 数据截断"))?
        .try_into()
        .unwrap();
    Ok(u32::from_le_bytes(bytes))
}

fn read_zip(path: &Path) -> io::Result<BTreeMap<String, Vec<u8>>> {
    let data = fs::read(path)?;
    if data.len() < 22 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "无效的 ZIP 文件",
        ));
    }
    let search_start = data.len().saturating_sub(22 + 65535);
    let eocd = (search_start..=data.len() - 22)
        .rev()
        .find(|&i| &data[i..i + 4] == b"PK\x05\x06")
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "未找到 ZIP 目录尾"))?;

    let entry_count = read_u16(&data, eocd + 10)? as usize;
    let cd_offset = read_u32(&data, eocd + 16)? as usize;

    let mut pos = cd_offset;
    let mut entries = BTreeMap::new();
    for _ in 0..entry_count {
        if data.get(pos..pos + 4) != Some(b"PK\x01\x02") {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "无效的 ZIP 中央目录头",
            ));
        }
        let method = read_u16(&data, pos + 10)?;
        let comp_size = read_u32(&data, pos + 20)? as usize;
        let name_len = read_u16(&data, pos + 28)? as usize;
        let extra_len = read_u16(&data, pos + 30)? as usize;
        let comment_len = read_u16(&data, pos + 32)? as usize;
        let local_offset = read_u32(&data, pos + 42)? as usize;

        let name = std::str::from_utf8(
            data.get(pos + 46..pos + 46 + name_len)
                .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "ZIP 文件名截断"))?,
        )
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?
        .to_owned();
        pos += 46 + name_len + extra_len + comment_len;

        if name.ends_with('/') {
            continue;
        }
        if data.get(local_offset..local_offset + 4) != Some(b"PK\x03\x04") {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "无效的 ZIP 本地文件头",
            ));
        }
        let local_name_len = read_u16(&data, local_offset + 26)? as usize;
        let local_extra_len = read_u16(&data, local_offset + 28)? as usize;
        let payload_start = local_offset + 30 + local_name_len + local_extra_len;
        let compressed = data
            .get(payload_start..payload_start + comp_size)
            .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "ZIP 条目数据截断"))?;

        let content = match method {
            0 => compressed.to_vec(),
            8 => {
                let mut decoder = DeflateDecoder::new(compressed);
                let mut out = Vec::new();
                decoder.read_to_end(&mut out)?;
                out
            }
            other => {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    format!("不支持的 ZIP 压缩方式：{other}"),
                ));
            }
        };
        entries.insert(name, content);
    }
    Ok(entries)
}
