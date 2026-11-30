// macOS SDK에는 libarchive.tbd만 있고 헤더가 없어서, 쓰는 함수만 직접 선언한다.
// 나중에 libarchive를 직접 번들하면(암호 RAR 등) 이 파일은 공식 헤더로 대체된다.
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

struct archive;
struct archive_entry;

#define ARCHIVE_EOF 1
#define ARCHIVE_OK 0
#define ARCHIVE_RETRY (-10)
#define ARCHIVE_WARN (-20)
#define ARCHIVE_FAILED (-25)
#define ARCHIVE_FATAL (-30)
#define AE_IFMT  0170000
#define AE_IFREG 0100000

struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
int archive_read_support_format_all(struct archive *);
int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
// 분할 압축: 조각 파일을 순서대로 이어 한 스트림으로 읽는다(NULL로 끝나는 목록). 3.7.4에서 RAR4·RAR5 분할, 7z·zip 바이트 분할, zip .z01 분할 확인.
int archive_read_open_filenames(struct archive *, const char **filenames, size_t block_size);
// ZIP(ZipCrypto·WinZip AES)만 풀린다. RAR/7z 암호는 3.7.4에서 지원 안 됨(확인함).
int archive_read_add_passphrase(struct archive *, const char *);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_skip(struct archive *);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);
int archive_format(struct archive *);

const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int archive_entry_size_is_set(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);
