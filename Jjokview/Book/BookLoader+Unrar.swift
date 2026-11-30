import Foundation

extension BookLoader {
    /// 암호 RAR 한 권. 이름·정렬·쪽 ID는 `libarchiveBook`과 똑같이 만든다(같은 RAR를 libarchive로 열었을 때와 같은 쪽 ID).
    /// 책 지문은 호출하는 쪽에서 "r:" + 파일 지문 그대로 준다. 바꾸면 북마크·위치를 잃는다.
    static func unrarBook(_ url: URL, parts: [URL]?, volume: VolumeRef, fingerprint: String, seriesKey: String,
                          cache: ArchiveCache, override: NameEncoding) throws -> Book {
        let reader = try cache.encryptedRAR(url, parts: parts, passwordKey: fingerprint)
        let raws = reader.entries.map { e in
            FilenameDecoder.RawName(bytes: e.rawName, utf8Flag: false, unicodeName: e.utf8Name)
        }
        let detected = FilenameDecoder.detect(raws)
        let enc = override == .automatic ? detected : override
        var pages: [Page] = []
        for (e, raw) in zip(reader.entries, raws) {
            let name = override == .automatic ? FilenameDecoder.decode(raw, using: enc)
                : FilenameDecoder.decode(FilenameDecoder.RawName(bytes: raw.bytes, utf8Flag: false, unicodeName: nil), using: enc)
            guard ImageFiles.isImage(name) else { continue }
            pages.append(Page(id: Hashing.hex(e.rawName, length: 16), name: name, ref: .unrar(reader, e.index)))
        }
        pages.sort { NaturalSort.less($0.name, $1.name) }
        guard !pages.isEmpty else { throw BookLoaderError.noImages }
        // solid면 물리 순서로 한 번 풀어 메모리에 쌓는다(필요한 이미지만). 일반 RAR는 쪽마다 푼다.
        reader.startExtraction(indices: Set(pages.compactMap { if case .unrar(_, let i) = $0.ref { return i } else { return nil } }))
        return Book(volume: volume, title: volume.title, fingerprint: fingerprint, seriesKey: seriesKey,
                    pages: pages, detectedEncoding: detected, usedEncoding: enc, recovered: false, hasAmbiguousNames: false)
    }
}
