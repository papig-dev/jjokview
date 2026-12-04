# 쪽뷰 / Jjokview (macOS 만화·웹툰 뷰어)

번들 ID `dev.papig.jjokview`. 표시명은 ko "쪽뷰", en "Jjokview"(`Resources/*.lproj/InfoPlist.strings`).

기획·실측 근거는 `ANALYSIS.md`(로컬 전용, 공개 저장소에는 없음). 벤치마크는 꿀뷰(Honeyview).

## 빌드
- **XcodeGen**: `project.yml`이 소스. 파일을 추가/삭제하면 `xcodegen generate` 필수(안 하면 "cannot find in scope").
- 빌드: `xcodebuild -project Jjokview.xcodeproj -scheme Jjokview -derivedDataPath build/dd build`
- 테스트: 같은 명령에 `test`. 테스트 호스트가 샌드박스라 테스트 번들 밖의 파일은 못 읽는다.
  그런 파일 검증은 Archive/·Book/ 소스를 swiftc로 묶은 명령줄 하니스로 한다(`-I Jjokview/CLibArchive`).
- arm64 전용(M1+), macOS 14+. 샌드박스(읽기 전용 + app-scope 북마크).

## 구조
- `Archive/` ZIP 자체 파서(central directory, zip64, 0x7075, 손상 시 로컬 헤더 스캔), libarchive(RAR/7z, 순차 해제 캐시), unrar(암호 RAR, 메모리로만), 파일명 인코딩 판정
- `Book/` 시리즈(권 목록)·권 로딩. 책 ID = 내용 지문, 쪽 ID = 원본 파일명 바이트 해시
- `Reader/` SpreadLayout(쪽 배치는 여기서만), SpreadScrollView(한쪽/두쪽), StripScrollView(세로), ReaderController(상태)
- `Library/` library.json(북마크·위치·시리즈 설정, 자동 삭제 없음), AccessBroker(보안 범위 북마크)
- `Keys/` 단축키는 물리 키코드로 저장(한글 입력 상태에서도 동작). 기본값 = 꿀뷰 + 맥 ⌘ 조합

## 규칙
- 파일명 디코딩은 EUC-KR이 아니라 CP949(`kCFStringEncodingDOSKorean`). 결과는 NFC.
- 인코딩 판정은 "첫 성공"이 아니라 점수 비교(SJIS가 CP949로 오류 없이 풀린다).
- 북마크·위치 기록은 절대 자동 삭제하지 않는다. library.json을 못 읽으면 백업하고 덮어쓰지 않는다.
- 권 사이 이동 시 세로 위치 등 이전 권 상태가 새 권으로 새지 않게 할 것(실제로 한 번 샜음).
- 한쪽 보기 = 두 쪽 스캔(가로 이미지)을 항상 반씩 나눔. 앱 전체 설정 `AppPreferences.splitSpreads`(기본 켬, 시리즈별 아님),
  S 키·보기 메뉴·설정 창이 같은 값을 바꾼다. 툴바 버튼은 두지 않음(한쪽 보기 버튼과 겹쳐 보임). 두쪽 보기는 그 이미지를 그대로 펼침면으로.
- 선명도: 끄기 / 글씨 선명 / 그림 선명 / AI 업스케일(macOS 26+). 강도는 방식별 0~1(`SharpenPreferences`, 앱 전체, 설정 창 슬라이더,
  툴바 선명도 메뉴의 "강도 조절…"). 캐시 키에 강도(%)가 들어간다. 세 방식 모두 **화면 크기까지 직접 키운 뒤** 처리한다
  (원본 해상도에서 걸고 레이어가 키우면 효과가 거의 사라진다).
  - 글씨 선명: Mitchell 확대 + 약한 블러 + sRGB 레벨(`sharpText`, 기본 0.5 = 흑점 0.20·백점 0.93·블러 0.61px).
    CIToneCurve 곡선은 회색 바탕 흰 글씨를 뭉개고(OCR 0.60→0.45), 언샤프·획 굵게·잡음 제거·확대 전 적용은 모두 손해였다.
  - 그림 선명: 원본에서 양방향 평활(CIKL 커널, deprecated 경고는 알고 둠 — Metal 커널은 Metal Toolchain 필요) → Lanczos 확대 →
    오버슛 제한 언샤프(흰 헤일로 없음). 기본 0.5. 글씨 선명 곡선을 그림에 쓰면 얼굴·종이가 날아가고 스크린톤이 부서진다.
  - AI: 화면 배율 1.5배 이상이고 입력 가로·세로 1920 이하일 때만 VTSuperResolutionScaler 4배 → Mitchell 축소 → 글씨 선명.
    아니면 글씨 선명. 세션 하나가 1.5GB+를 잡아 2개까지만 두고 AI를 끄면 `releaseSessions()`.
  - 예전 저장값 light/strong은 글씨 선명으로 읽는다. 툴바 선명도는 현재 단계가 글자로 보이는 선택 버튼(켜지면 강조색).
- 자동 넘기기(P·⌘⌥P 켜기/끄기, 넘기는 중엔 스페이스·Esc도 멈춤 / , 느리게 / . 빠르게): 쪽 보기는 간격 타이머(`AutoPlayPreferences.interval`, 기본 5초),
  세로는 디스플레이 링크로 흐르는 스크롤(`speed`, 기본 70pt/s, 휠 조작 시 1.5초 멈춤). 권 끝에서 다음 권으로 이어감(옵션).
  툴바 버튼은 시계 아이콘에 숫자 배지(2/5/10), 세로는 거북이·속도계·토끼 아이콘. 누르면 값 선택 메뉴.
  툴바는 `.space`로 [확대·선명도] / [자동 넘기기] / [북마크]를 서로 다른 캡슐로 나눈다.
- `@Published`는 값이 바뀌기 **직전**에 알린다. sink에서 새 값을 읽어야 하면 다음 차례(`DispatchQueue.main.async`)로 미룬다(자동 넘기기 타이머가 안 돌던 원인).
- 새 시리즈 기본값은 설정 창 값. 마지막 사용 설정을 따라가지 않는다(웹툰→만화 세로 전염 버그).
- 손상·악성 zip: 크기 계산은 덧셈 대신 `size - offset` 뺄셈으로 검사, 한 쪽 해제 상한 256MB(`ZipArchive.maxEntryBytes`),
  크기 읽기(`prefix`)는 앞 64KB만 푼다. 잘린 마지막 엔트리는 버리지 않고 남은 데이터까지 푼다.
- 인코딩 판정: 전부 유효한 UTF-8이어도 2바이트 글자(U+0080–07FF)가 있으면 CP949 후보와 점수 비교("1화"→"1ȭ" 사례).
- 저장소(LibraryStore)는 메인 스레드 전용. 백그라운드로는 `store.recent` 복사본을 넘긴다. Codable은 `lenient`로 필드 누락·모르는 값 허용.
- 열기 요청은 `requestID`로 늦게 온 결과를 버린다. 디코딩 콜백은 `controller.book === book`을 확인한다. 캐시 키는 `book.cacheKey`(지문+인코딩).
- RAR/7z 해제 스레드는 reader가 아닌 공유 State만 잡는다(권을 넘기면 `cancel()`로 멈춤). `ArchiveCache.keepOnly`로 이전 파일을 놓는다.
- 분할 압축(`Archive/MultipartArchive.swift`): `책.part1.rar…`, `책.rar+.r00…`, `책.7z.001…`(zip·rar·tar도), `책.z01…+책.zip`.
  권 목록엔 첫 조각(.zip 분할은 .zip)만 보이고 뒤 조각을 열면 첫 조각으로 연다. libarchive `archive_read_open_filenames`로 이어 읽음
  (시스템 3.7.4로 RAR4·RAR5 분할, 7z·zip 바이트 분할, zip .z01 분할 실측 확인). partN 이름이어도 RAR 헤더가 분할이 아니면 따로 권.
  빠진 조각은 이름 번호 구멍 + RAR 끝 블록(다음 조각 있음)·7z 서명 헤더(전체 크기)로 찾아 이름으로 알린다. 폴더를 못 읽으면 폴더 권한 요청 후 다시 연다.
- 암호 묶음 zip(권 zip만 든 것)은 `decryptor(force:)`로 연다 — 0.2.2까지 "그림이 암호일 때만" 조건 때문에 암호를 묻지도 않고 못 열었다.
- 암호: ZIP(ZipCrypto·AES)만 libarchive `archive_read_add_passphrase`로 푼다. 목록·이름은 우리 ZIP 파서, 데이터만 libarchive(`ZipDecryptor`가 이름 바이트로 짝).
  풀린 내용은 디스크 캐시에 쓰지 않는다(쪽마다 열어 그 엔트리만). 암호는 메모리(`ArchivePasswords`)에만, 이번 실행에서 맞은 암호를 다음 권에 먼저 시도.
  7z 암호는 3.7.4가 못 푼다(실측) → `ArchivePasswordError.unsupported`. 입력 창·폴더 권한은 `UI/ArchivePrompt.swift`, `showError(_:retry:)`로 다시 연다.
- 암호 RAR = 번들한 **UnRAR 7.23 소스**(`ThirdParty/unrar/`, unRAR 라이선스 — MIT 아님, RAR 압축기 제작·알고리즘 재현 금지).
  정적 라이브러리 타깃 `unrar` + C 래퍼 `CUnrar/jv_unrar.{h,cpp}` + `Archive/UnrarReader.swift`. 암호 없는 RAR는 계속 libarchive
  (`UnrarReader.isEncryptedRAR`가 헤더만 훑어 암호면 unrar로; libarchive 3.7.4는 RAR5 파일 암호를 암호인 줄도 모른다).
  책 지문은 그대로 "r:", 쪽 ID는 libarchive와 같은 바이트(유니코드 이름은 분해형 UTF-8, RAR4 코드페이지 이름은 원본 바이트) — `UnrarTests`가 비교.
  풀린 쪽은 디스크에 안 쓴다: 일반 RAR는 쪽마다 열어 메모리로, solid는 백그라운드 순차 해제로 메모리에(상한 1GB, 넘으면 그 쪽만 다시 풂).
  unrar 에러 상태가 전역이라 래퍼가 전역 잠금으로 호출을 직렬화. 다음 조각은 넘겨준 조각 목록(inode 비교) 밖이면 거부.
  로컬 패치 2개(`ThirdParty/patches/`): RAR4 코드페이지 이름을 macOS에서 원본 바이트로 / 7.30 beta 2 보안 수정 백포트
  (7.23은 "split before" 머리글마다 재귀 → 조작된 250KB RAR로 스택 넘침, 암호 없는 RAR도 머리글 검사 때문에 노출). 7.30 안정판으로 올리면 백포트 패치는 뺀다.
  래퍼는 비solid 항목이 256MB를 넘으면 즉시 중단, 사전 1GB 초과 거부. 버전·SHA-256은 `ThirdParty/unrar/VERSION.md`.
  **릴리스마다 rarlab.com/rar_add.htm에서 새 안정판 unrarsrc 확인**(보안 수정 이력: 2022 경로 탈출 CVE-2022-30333, 2023 RAR4 복구 볼륨 오버플로 CVE-2023-40477).
- PDF(`Book/PDFSource.swift`): 권 하나(`VolumeRef.archive`, 책 ID `p:`+지문, 쪽 ID `pdf<번호>`). 스캔 PDF(쪽마다 DCT 이미지 하나·회전/마스크 없음·
  비율 2% 안)는 그 JPEG 바이트를 그대로, 나머지는 CoreGraphics로 긴 변 3200px(24MP 상한) 렌더 → JPEG 0.92, 최근 6장 캐시.
  쪽 크기는 풀지 않고 `Page.intrinsicSize`. 암호 PDF는 암호 ZIP과 같은 입력 창(CG 암호는 ASCII만). JS 엔진 없음.
  **디코더 허용 목록에서 jpeg-2000을 빼면 안 된다**: CoreGraphics가 PDF를 그릴 때도 이 목록을 따라 JPX 쪽이 빈 쪽이 된다(archive.org PDF 실측).
- 속도(2026-12-01 실측, 200쪽 남짓 약 120MB 권): 암호 RAR·ZIP은 쪽마다 새로 열면 암호 키를 다시 계산해 쪽당 7–40ms, 쪽 크기 재기 1.3–8.6초였다.
  `Archive/ForwardCursors.swift` = 열어 둔 핸들 2개로 앞으로만 이어 읽기(뒤로 가면 다시 열기) → 크기 재기 RAR 0.07–0.1초(무압축)·
  약 1.4초(압축, 백그라운드), 암호 ZIP 약 0.7초(앞 64KB만). 이어 읽기 쪽당 ~0.5ms(RAR). 사전 64MB 넘는 RAR(solid는 전체 최대 사전)은
  핸들을 열어 두지 않는다. `closeAll()`은 메인 스레드에서 기다리지 않는다(읽는 중이면 그 스레드가, 아니면 백그라운드에서 닫음 —
  unrar 닫기는 전역 잠금을 기다린다). 웹툰 판정용 앞 6쪽 크기는 열기 스레드에서 잰다(메인에서 재면 암호 RAR을 풀었다).
  암호 ZIP 쪽당 ~11ms는 libarchive ZipCrypto 복호화 자체(열기 비용 아님).
- PDF 그리기: 시간 대부분이 PDF 안 JBIG2·JPX 해독이라 작게 그려도 안 빨라진다(300px가 1200px보다 느림). 그래서 그리기용 문서를 최대 3개
  따로 열어 동시에 그리고(`renderPool`), 화면 크기(1000–3200px)로 그려 JPEG 왕복 없이 바로 쓴다(`Page.renderedImage`).
  쪽 표시 183–357 → 57–221ms, 썸네일 전체 5–12초 → 0.5–2.3초. `data()`(⌘C 등)는 3200px JPEG 그대로.
  같은 쪽은 한 번만 그린다(그리는 중이면 기다림, 최근 2장 보관) — 보정 켜면 보정 전·후 요청이 같은 쪽을 동시에 그렸다.
- 디코더 허용 목록(`ImageFiles.restrictDecoders`, macOS 14.2+)은 프로세스에서 한 번만 정할 수 있다(두 번째 -50). 이름만 .jpg인 PDF·TGA 차단.
- 툴바: 읽기 화면은 safe area(툴바 아래)에 둔다(`.fullSizeContentView`라 밑에 깔면 화면 맞춤이 쪽 위를 가렸다). 전체 화면은 툴바·메뉴 자동 숨김.
- **오토레이아웃 우선순위 500 초과 제약은 창 크기를 정한다**(창 끌기는 510). 0.2.0 쪽 막대 폭 제약(750)이 창을 592pt에 묶었다 → 250.
- UI 문자열은 `String(localized:)` + `Resources/Localizable.xcstrings`(en 원문, ko 번역). 새 문자열 추가 시 ko도 채울 것.

- 새 버전 알림(`App/UpdateChecker.swift`): 하루 한 번 GitHub `releases/latest`의 tag(`v0.1.0` 형식)만 읽고 다운로드 페이지를 연다.
  자동 설치는 하지 않는다(Sparkle 안 씀). App Store판(번들에 `_MASReceipt`)이면 메뉴·설정·확인 모두 꺼진다. 네트워크 권한은 이것 때문.
  릴리스 태그는 반드시 `v<MARKETING_VERSION>`, draft/prerelease는 무시된다.
- 배포: `scripts/release.sh`(Developer ID 서명 → DMG → 공증 → 스테이플). `adhoc` 인자는 이 맥 확인용.

- 경로 비교는 `URL ==` 금지, `comparablePath`(standardized + NFC)로. 연 파일 URL은 경로 전체 NFD, 폴더 목록은 파일명만 NFC라
  한글 시리즈에서 현재 권을 못 찾아 다음 권으로 못 넘어갔다(`VolumeRef ==`, 이어보기 lastPath 비교).
- 보정 결과 렌더: 지연 CGImage를 우리 비트맵에 그려서 만든다(`createImage`). 기본 createCGImage는 큰 결과를 지연 이미지로 줘서
  레이어가 그릴 때마다(메인 스레드) 필터를 다시 돌렸고, `deferred:false`/`render(toBitmap:)`는 장마다 GPU 메모리가 약 330MB씩 쌓였다.
  결과 픽셀 상한 `maxEnhancedPixels`(24MP), 넘으면 레이어가 키운다.
- AI 끄기: `AIUpscaler.releaseSessions()`가 generation을 올려 큐에 남은 AI 요청을 건너뛰게 한다(안 하면 세션을 다시 만들어 1GB 가까이 붙잡음).
  다른 창이 AI를 쓰면 닫지 않는다. 쪽 보기·세로 보기 모두 보정 전 이미지를 먼저 보여주고, 창 크기를 끄는 동안에는 보정 요청을 하지 않는다.

- 마우스(`Reader/ReaderMouse.swift`): 한 번 클릭 = 넘김(`ClickMode` sides 기본: RTL은 왼쪽이 다음, 세로는 아래 절반이 한 화면 아래 /
  buttons: 꿀뷰식 왼쪽 다음·오른쪽 이전 / off), 끌기 = 팬. 두 번 클릭 확대는 없앴다(첫 클릭에 넘어감).
  **NSClipView는 클릭을 스크롤 뷰로 넘기지 않는다** → `CenteringClipView`가 mouseDown/rightMouseDown을 전달(안 하면 쪽 바깥 빈 곳 클릭이 무시됨).
- 대사 검색(`Book/PageText.swift` 인식·검색·캐시, `Reader/PageTextIndexer.swift`, `UI/TextSearchView.swift`, 편집 > 대사 찾기 ⌘F):
  Vision `.accurate` OCR을 권을 열고 1.5초 뒤 .utility로 지금 쪽부터 끝까지, 그다음 처음부터. 만화 170여 쪽 약 27초, 검색 2ms.
  언어: 맥이 한·일·중이면 그 언어+영어, 아니면 영어+자동 감지(영어만이면 한글을 하나도 못 읽음, 자동 감지는 2배 느림).
  인식 이미지는 짧은 변 2000px·전체 40MP까지, 띠마다 취소 확인. 줄마다 위치(0~1, 왼쪽 위 원점)를 저장해
  결과를 누르면 그 줄에 노란 상자를 3초 띄운다(`Reader/SearchHighlight.swift`, 쪽 레이어의 하위 레이어, 반쪽은 좌표 변환).
  세로로 긴 조각은 폭×2 높이 띠로 잘라 읽는다(600×9000을 통째로 넘기면 Vision이 아무것도 못 읽음 — 실측).
  결과는 Caches/PageText/<지문 해시>.json(쪽 ID별, 인코딩을 바꿔도 다시 안 읽음). 설정에서 끄면 폴더째 지운다.
  **암호 책(`Book.isEncrypted`)은 디스크에 안 쓴다.** 암호 묶음 zip 안의 권은 쪽 참조가 평범한 `.zip`이라
  `Book.encryptedSource`로 따로 표시한다(0.2.3 점검에서 발견: 표지가 든 암호 묶음이면 대사가 평문 캐시로 저장됐다).
  검색은 글자·숫자만 비교(띄어쓰기·문장부호 무시), 4글자 이상만 한 글자 다름 허용("비슷함", 정확한 결과 뒤에).
  읽는 동안 `beginActivity(.userInitiatedAllowingIdleSystemSleep)`로 App Nap을 막는다(뒤에 있으면 83쪽이 27초 동안 0쪽 — 실측, 진행이 멈춘 것처럼 보였다).
  Vision 실패는 nil(빈 쪽과 구별) — 실패를 "글자 없음"으로 저장해 그 권이 영영 검색되지 않은 적이 있다(83쪽 중 82쪽 빈 결과).
  디버그: `JVTEXT` 로그(start/run/cancelled/finished), 스크립트 `textreset`(저장분 지우고 다시 읽기), `searchopen:N`(N번째 결과 누르기).
  결과를 누르면 줄이 있는 반쪽(두 쪽 스캔)으로 가고, 줄이 화면 밖이면(확대·세로 보기) 그 줄까지 스크롤한다(`revealSearchHighlight`).
  괄호 속 한자(예: "도서관(圖書館)"): 한국어 인식기는 못 읽고 언어를 섞어도 안 된다. 괄호가 있는 줄만 번체 중국어로 다시 읽어
  괄호 수가 같으면 한자로 바꾼다. 한국어 쪽이 한글만이면 그 부분을 여백 두 가지로 잘라 한국어로 다시 읽어 같은 글자가 나오면
  진짜 한글로 두고 바꾸지 않는다("(웃음)"·"(검)"이 "(号)"·"(石)"로 바뀌던 것). 맥 언어가 한국어일 때만. 저장 형식 3.
- ⌘C = 보이는 쪽의 글자(대사) 복사(`ReaderController.copyText`, 반쪽이면 그 반의 줄만, 안 읽은 쪽은 그 자리에서 읽음),
  ⇧⌘C = 쪽 그림 복사(0.2.3까지 ⌘C). 글자가 없으면 그림으로 대신하지 않고 알린다. 디버그 `copytext`.
  복사 글자는 `PageText.dialogue`로 말풍선 단위로 묶어 한 문장으로 잇고(위아래 간격 ≤ 줄 높이 0.9배·가로 30% 겹침),
  세로로 겹치는 말풍선끼리 한 행·행 안은 책의 읽기 방향 순서. Vision이 주는 순서는 왼쪽 세로줄을 다 읽고 오른쪽으로 가서 읽는 순서가 아니다.
  행: 위아래로 겹치거나, 4% 안으로 어긋났어도 가로로 0.1 넘게 떨어졌으면(다른 칸) 같은 행. 가로로 붙어 비스듬히 쌓인
  말풍선은 위의 것 먼저. 글자 높이가 1.8배 넘게 다른 줄(효과음)은 말풍선으로 묶지 않는다.
  펼침면(가로 1.15배 넘는 한 장을 통째로 볼 때)은 반씩 나눠 한 쪽을 다 읽고 다음 쪽으로(나누지 않으면 양쪽 위가 한 행이 됐다).
  한국 만화(왼쪽→오른쪽) 한 쪽에서 말풍선 9개 순서가 실제와 맞았다. 칸 경계는 모르므로 복잡한 칸 배치에서는 틀릴 수 있다.
  한자 후보 판정은 문장부호를 뺀 글자로(“(웃음!)”은 한글), 겹괄호 줄은 손대지 않음, 다시 읽기 "오류"면 한글로 두고
  "빈 결과"면 한자 후보. 긴 한글(7자 이상)·숫자만·문장부호만인 괄호는 건너뛴다(쪽마다 추가 인식 횟수를 줄임).
- **Vision이 통째로 실패하면 디스크 여유부터 볼 것**: 신경망 엔진이 모델 준비에 268MB 임시 파일을 쓰는데, 디스크가 차면
  모든 인식이 `e5rtError 13`·`unknownError`로 실패했다(2026-12-04, 리뷰어 빌드 폴더 3GB+테스트 결과 1.9GB가 쌓여 여유 329MB).
  처음엔 프로세스 간 경쟁으로 오판했다. 리뷰어는 `build/<이름>`에 빌드하니 리뷰 뒤 지울 것. 앱은 Vision 호출을 한 번에 하나로 줄 세우고
  실패하면 0.2·0.5·1초 쉬고 다시 한다.
  저장분 지우기는 설정 창이 직접 한다(책을 연 창이 없을 때도). 저장·지우기는 `PageTextCache`의 잠금으로 줄 세우고, 저장은 잠금 안에서 켜짐을 다시 본다.
  검색 칸은 ⌘F 요청(`wantsSearchFocus`) 때만 포커스를 잡는다(검색 탭이 열린 채 책을 열면 방향키를 빼앗았다).
  내장 언어 모델(Foundation Models)로 줄거리 질문은 넣지 않았다: 2026-12 실험에서 쪽 그림만 주면 대사를 지어내고,
  OCR 요약 경로도 오답, 싸움 장면은 안전 필터에 막혔다. 찾은 글자를 그대로 보여주는 것까지만.
- 같은 파일 권(`BookLoader.sameFileVolumes`): 열 때 시리즈에서 크기가 같은 압축 파일만 지문을 비교해, 같으면 토스트로 알린다
  (18권 파일이 17권과 바이트까지 같은 경우). 책 ID가 내용 지문이라 둘은 읽던 위치·북마크를 함께 쓴다. 폴더·묶음 압축 안 권은 대상 아님.
- 이어보기·최근 메뉴는 `displayTitle`(확장자 없음) + `seriesName`(폴더/묶음 압축 이름)으로 같은 이름 권을 구분. 창 부제목 = 시리즈 · n / N.

- 쪽 막대(`Reader/PageBar.swift`): 읽기 화면 아래 80pt에 마우스가 오면 표시, 2.5초 뒤 숨김. 끄는 동안 썸네일 미리보기, 놓으면 이동.
  RTL은 layoutDirection으로 막대를 뒤집는다. step을 주면 눈금 점이 찍혀 쓰지 않는다. 숨었을 때·막대 위 빈 곳은 클릭을 아래로 넘긴다.
- 사이드바 탭: 북마크 / 쪽 목록(`PageGrid`, 썸네일 격자). 오른쪽 클릭 메뉴는 `ReaderWindowController.contextMenu()`(꿀뷰식 클릭 모드에선 오른쪽 클릭 = 이전 쪽이라 메뉴 없음).
- SwiftUI 화면 확인: 스크립트 `pagebar`(또는 `pagebar:drag`) → `snapbar:이름`, `sidebar` → `snapsidebar:이름`(cacheDisplay라 머티리얼은 흐리게 나옴),
  오른쪽 클릭 메뉴는 `menu`(timings.txt에 항목·체크 기록).

## 검증 도구 (Debug 빌드 전용)
`open --env JJOKVIEW_SCRIPT="wait:3;do:layoutDouble;snap:a;page:10;quit" -a build/dd/Build/Products/Debug/Jjokview.app <파일>`
- 스냅샷·상태는 `~/Library/Containers/dev.papig.jjokview/Data/tmp/snapshots/`(`state.txt`에 쪽·설정·토스트, `timings.txt`에 보정 시간·업데이트 확인 결과)
- 업데이트 알림 확인: `--env JJOKVIEW_UPDATE_URL=<다른 저장소의 releases/latest>`(Debug 전용)
- **실제 기록을 건드리지 않으려면** `--env JJOKVIEW_LIBRARY=이름.json`(Debug 전용): 컨테이너 tmp의 그 파일을 library.json 대신 쓰고 최근 항목에도 안 넣는다.
- 컨테이너 폴더를 못 읽는 환경(macOS 앱 데이터 보호)에서는 스냅샷 대신 `searchlog`처럼 `Logger(subsystem: "dev.papig.jjokview")`
  공개 로그로 남기고 `/usr/bin/log show --predicate 'subsystem == "dev.papig.jjokview"'`로 읽는다(NSLog 인자는 <private>로 가려진다).
  검색 확인: `find`(⌘F) · `search:보물` · `searchlog`.
- 클릭 확인: 스크립트 `click:0.2,0.5` / `rclick:x,y`(읽기 영역 비율, 위에서부터). 이 환경은 System Events 클릭이 창을 못 찾는다.
- 스냅샷은 쪽 레이어만 직접 합성한다(툴바·SwiftUI는 안 나옴, 빈 곳은 자홍색). 창 전체 모습은 화면 녹화 권한이 필요.

## 검증 기록
- 2026-09-27 코드·UX 리뷰(팀원 2명)에서 나온 크래시 4종, CP949 오판정, 다 읽음 고착, 연타로 권 넘김, 데이터 경쟁 등을 수정하고
  `JjokviewTests/CoreTests.swift` 회귀 테스트(22개)와 `Fixtures/`의 손상 zip으로 고정했다.

- 2026-12-04 0.2.3 3축 리뷰 두 번(팀원 3명씩): 암호 묶음 zip 안 권의 대사가 평문 캐시로 저장될 수 있던 문제(+그림 없는 암호 묶음이
  아예 안 열리던 0.2.2 버그), 실제 만화 대사가 테스트 문장에 들어간 것, 영어 탭 잘림, 책 없을 때 설정 꺼도 캐시 남음, 반쪽 스캔에서
  강조가 안 보이던 것 등 수정. App Nap으로 인식이 멈춘 것처럼 보이던 것과 Vision 실패가 빈 쪽으로 저장되던 것은 실사용에서 발견.
- 2026-11-30 코드·UX 리뷰(팀원 2명) → 0.2.1: 창 폭 고정(0.2.0 회귀), 잘린 zip 크래시, Int.min 크래시, 자동 넘기기 창 누수·재시도 폭주,
  웹툰 다 읽음, AI 세션·보안 범위 접근 누수, 반쪽 이어보기 등 수정. zip 퍼징 3000회, 창 폭 회귀 테스트. 분할·암호(ZIP·RAR)·PDF 추가.
  archive.org 공개 만화 PDF 3권(JBIG2+JPX, 153쪽) 빈 쪽 0, 쪽당 150–210ms 실측.

## 남은 일
- 암호 7z(7-Zip 소스 번들 필요), libarchive 3.8.x 번들(현재 시스템 3.7.4를 헤더 직접 선언으로 링크)
- Metal CI 커널. (Sparkle 자동 설치는 하지 않기로 함 — 새 버전 알림 + 다운로드 페이지로 충분, 기능 우선. 2026-09-27)
