#include "ArchiveBridge.h"
#include "PrivateHeaders/archive.h"
#include "PrivateHeaders/archive_entry.h"
#include <dlfcn.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <locale.h>
#ifdef __APPLE__
#include <xlocale.h>
#include <sys/xattr.h>
#endif


/* macOS ships a runtime archive library but SDKs may omit its public
 * headers or link stub. Use upstream declarations and resolve symbols from
 * the fixed system path. Do not search Homebrew or user-controlled paths.
 * Retain the handle for the lifetime of the process; pthread_once makes
 * the symbol table safe to share across archive workers. */
static pthread_once_t ds_archive_once = PTHREAD_ONCE_INIT;
static void *ds_archive_library;
static char ds_archive_load_error[256] = "System archive library unavailable.";
static int ds_archive_ready;
static __typeof__(&archive_entry_filetype) ds_archive_entry_filetype;
static __typeof__(&archive_entry_free) ds_archive_entry_free;
static __typeof__(&archive_entry_hardlink) ds_archive_entry_hardlink;
static __typeof__(&archive_entry_new) ds_archive_entry_new;
static __typeof__(&archive_entry_pathname) ds_archive_entry_pathname;
static __typeof__(&archive_entry_set_filetype) ds_archive_entry_set_filetype;
static __typeof__(&archive_entry_set_pathname) ds_archive_entry_set_pathname;
static __typeof__(&archive_entry_set_perm) ds_archive_entry_set_perm;
static __typeof__(&archive_entry_set_size) ds_archive_entry_set_size;
static __typeof__(&archive_entry_size) ds_archive_entry_size;
static __typeof__(&archive_entry_symlink) ds_archive_entry_symlink;
static __typeof__(&archive_error_string) ds_archive_error_string;
static __typeof__(&archive_filter_code) ds_archive_filter_code;
static __typeof__(&archive_filter_count) ds_archive_filter_count;
static __typeof__(&archive_read_close) ds_archive_read_close;
static __typeof__(&archive_read_data) ds_archive_read_data;
static __typeof__(&archive_read_free) ds_archive_read_free;
static __typeof__(&archive_read_new) ds_archive_read_new;
static __typeof__(&archive_read_next_header) ds_archive_read_next_header;
static __typeof__(&archive_read_open_filename) ds_archive_read_open_filename;
static __typeof__(&archive_read_support_filter_all) ds_archive_read_support_filter_all;
static __typeof__(&archive_read_support_format_7zip) ds_archive_read_support_format_7zip;
static __typeof__(&archive_read_support_format_rar) ds_archive_read_support_format_rar;
static __typeof__(&archive_read_support_format_rar5) ds_archive_read_support_format_rar5;
static __typeof__(&archive_read_support_format_raw) ds_archive_read_support_format_raw;
static __typeof__(&archive_read_support_format_tar) ds_archive_read_support_format_tar;
static __typeof__(&archive_read_support_format_zip) ds_archive_read_support_format_zip;
static __typeof__(&archive_write_add_filter_bzip2) ds_archive_write_add_filter_bzip2;
static __typeof__(&archive_write_add_filter_gzip) ds_archive_write_add_filter_gzip;
static __typeof__(&archive_write_add_filter_xz) ds_archive_write_add_filter_xz;
static __typeof__(&archive_write_add_filter_zstd) ds_archive_write_add_filter_zstd;
static __typeof__(&archive_write_close) ds_archive_write_close;
static __typeof__(&archive_write_data) ds_archive_write_data;
static __typeof__(&archive_write_finish_entry) ds_archive_write_finish_entry;
static __typeof__(&archive_write_free) ds_archive_write_free;
static __typeof__(&archive_write_header) ds_archive_write_header;
static __typeof__(&archive_write_new) ds_archive_write_new;
static __typeof__(&archive_write_open_fd) ds_archive_write_open_fd;
static __typeof__(&archive_write_set_format_7zip) ds_archive_write_set_format_7zip;
static __typeof__(&archive_write_set_format_pax_restricted) ds_archive_write_set_format_pax_restricted;
static __typeof__(&archive_write_set_format_raw) ds_archive_write_set_format_raw;
static __typeof__(&archive_write_set_format_zip) ds_archive_write_set_format_zip;
static __typeof__(&archive_read_support_format_ar) ds_archive_read_support_format_ar;
static __typeof__(&archive_read_support_format_cpio) ds_archive_read_support_format_cpio;
static __typeof__(&archive_read_support_format_iso9660) ds_archive_read_support_format_iso9660;
static __typeof__(&archive_read_support_format_xar) ds_archive_read_support_format_xar;
static __typeof__(&archive_entry_perm) ds_archive_entry_perm;
static __typeof__(&archive_entry_set_symlink) ds_archive_entry_set_symlink;
static __typeof__(&archive_entry_mtime) ds_archive_entry_mtime;
static __typeof__(&archive_entry_mtime_nsec) ds_archive_entry_mtime_nsec;
static __typeof__(&archive_entry_mtime_is_set) ds_archive_entry_mtime_is_set;
static __typeof__(&archive_entry_set_mtime) ds_archive_entry_set_mtime;
static __typeof__(&archive_format) ds_archive_format;
static void ds_archive_load(void) {
#ifdef __APPLE__
    ds_archive_library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!ds_archive_library) ds_archive_library = dlopen("/usr/lib/libarchive.dylib", RTLD_NOW | RTLD_LOCAL);
#else
    /* Portable test path; macOS never uses this search. */
    ds_archive_library = dlopen("libarchive.so.13", RTLD_NOW | RTLD_LOCAL);
#endif
    if (!ds_archive_library) return;
    ds_archive_entry_filetype = (__typeof__(ds_archive_entry_filetype))dlsym(ds_archive_library, "archive_entry_filetype");
    if (!ds_archive_entry_filetype) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_filetype."); goto unavailable; }
    ds_archive_entry_free = (__typeof__(ds_archive_entry_free))dlsym(ds_archive_library, "archive_entry_free");
    if (!ds_archive_entry_free) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_free."); goto unavailable; }
    ds_archive_entry_hardlink = (__typeof__(ds_archive_entry_hardlink))dlsym(ds_archive_library, "archive_entry_hardlink");
    if (!ds_archive_entry_hardlink) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_hardlink."); goto unavailable; }
    ds_archive_entry_new = (__typeof__(ds_archive_entry_new))dlsym(ds_archive_library, "archive_entry_new");
    if (!ds_archive_entry_new) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_new."); goto unavailable; }
    ds_archive_entry_pathname = (__typeof__(ds_archive_entry_pathname))dlsym(ds_archive_library, "archive_entry_pathname");
    if (!ds_archive_entry_pathname) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_pathname."); goto unavailable; }
    ds_archive_entry_set_filetype = (__typeof__(ds_archive_entry_set_filetype))dlsym(ds_archive_library, "archive_entry_set_filetype");
    if (!ds_archive_entry_set_filetype) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_set_filetype."); goto unavailable; }
    ds_archive_entry_set_pathname = (__typeof__(ds_archive_entry_set_pathname))dlsym(ds_archive_library, "archive_entry_set_pathname");
    if (!ds_archive_entry_set_pathname) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_set_pathname."); goto unavailable; }
    ds_archive_entry_set_perm = (__typeof__(ds_archive_entry_set_perm))dlsym(ds_archive_library, "archive_entry_set_perm");
    if (!ds_archive_entry_set_perm) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_set_perm."); goto unavailable; }
    ds_archive_entry_set_size = (__typeof__(ds_archive_entry_set_size))dlsym(ds_archive_library, "archive_entry_set_size");
    if (!ds_archive_entry_set_size) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_set_size."); goto unavailable; }
    ds_archive_entry_size = (__typeof__(ds_archive_entry_size))dlsym(ds_archive_library, "archive_entry_size");
    if (!ds_archive_entry_size) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_size."); goto unavailable; }
    ds_archive_entry_symlink = (__typeof__(ds_archive_entry_symlink))dlsym(ds_archive_library, "archive_entry_symlink");
    if (!ds_archive_entry_symlink) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_entry_symlink."); goto unavailable; }
    ds_archive_error_string = (__typeof__(ds_archive_error_string))dlsym(ds_archive_library, "archive_error_string");
    if (!ds_archive_error_string) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_error_string."); goto unavailable; }
    ds_archive_filter_code = (__typeof__(ds_archive_filter_code))dlsym(ds_archive_library, "archive_filter_code");
    if (!ds_archive_filter_code) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_filter_code."); goto unavailable; }
    ds_archive_filter_count = (__typeof__(ds_archive_filter_count))dlsym(ds_archive_library, "archive_filter_count");
    if (!ds_archive_filter_count) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_filter_count."); goto unavailable; }
    ds_archive_read_close = (__typeof__(ds_archive_read_close))dlsym(ds_archive_library, "archive_read_close");
    if (!ds_archive_read_close) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_close."); goto unavailable; }
    ds_archive_read_data = (__typeof__(ds_archive_read_data))dlsym(ds_archive_library, "archive_read_data");
    if (!ds_archive_read_data) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_data."); goto unavailable; }
    ds_archive_read_free = (__typeof__(ds_archive_read_free))dlsym(ds_archive_library, "archive_read_free");
    if (!ds_archive_read_free) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_free."); goto unavailable; }
    ds_archive_read_new = (__typeof__(ds_archive_read_new))dlsym(ds_archive_library, "archive_read_new");
    if (!ds_archive_read_new) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_new."); goto unavailable; }
    ds_archive_read_next_header = (__typeof__(ds_archive_read_next_header))dlsym(ds_archive_library, "archive_read_next_header");
    if (!ds_archive_read_next_header) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_next_header."); goto unavailable; }
    ds_archive_read_open_filename = (__typeof__(ds_archive_read_open_filename))dlsym(ds_archive_library, "archive_read_open_filename");
    if (!ds_archive_read_open_filename) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_open_filename."); goto unavailable; }
    ds_archive_read_support_filter_all = (__typeof__(ds_archive_read_support_filter_all))dlsym(ds_archive_library, "archive_read_support_filter_all");
    if (!ds_archive_read_support_filter_all) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_support_filter_all."); goto unavailable; }
    ds_archive_read_support_format_7zip = (__typeof__(ds_archive_read_support_format_7zip))dlsym(ds_archive_library, "archive_read_support_format_7zip");
    ds_archive_read_support_format_rar = (__typeof__(ds_archive_read_support_format_rar))dlsym(ds_archive_library, "archive_read_support_format_rar");
    ds_archive_read_support_format_rar5 = (__typeof__(ds_archive_read_support_format_rar5))dlsym(ds_archive_library, "archive_read_support_format_rar5");
    ds_archive_read_support_format_raw = (__typeof__(ds_archive_read_support_format_raw))dlsym(ds_archive_library, "archive_read_support_format_raw");
    ds_archive_read_support_format_tar = (__typeof__(ds_archive_read_support_format_tar))dlsym(ds_archive_library, "archive_read_support_format_tar");
    if (!ds_archive_read_support_format_tar) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_support_format_tar."); goto unavailable; }
    ds_archive_read_support_format_zip = (__typeof__(ds_archive_read_support_format_zip))dlsym(ds_archive_library, "archive_read_support_format_zip");
    if (!ds_archive_read_support_format_zip) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_read_support_format_zip."); goto unavailable; }
    ds_archive_write_add_filter_bzip2 = (__typeof__(ds_archive_write_add_filter_bzip2))dlsym(ds_archive_library, "archive_write_add_filter_bzip2");
    ds_archive_write_add_filter_gzip = (__typeof__(ds_archive_write_add_filter_gzip))dlsym(ds_archive_library, "archive_write_add_filter_gzip");
    ds_archive_write_add_filter_xz = (__typeof__(ds_archive_write_add_filter_xz))dlsym(ds_archive_library, "archive_write_add_filter_xz");
    ds_archive_write_add_filter_zstd = (__typeof__(ds_archive_write_add_filter_zstd))dlsym(ds_archive_library, "archive_write_add_filter_zstd");
    ds_archive_write_close = (__typeof__(ds_archive_write_close))dlsym(ds_archive_library, "archive_write_close");
    if (!ds_archive_write_close) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_close."); goto unavailable; }
    ds_archive_write_data = (__typeof__(ds_archive_write_data))dlsym(ds_archive_library, "archive_write_data");
    if (!ds_archive_write_data) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_data."); goto unavailable; }
    ds_archive_write_finish_entry = (__typeof__(ds_archive_write_finish_entry))dlsym(ds_archive_library, "archive_write_finish_entry");
    if (!ds_archive_write_finish_entry) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_finish_entry."); goto unavailable; }
    ds_archive_write_free = (__typeof__(ds_archive_write_free))dlsym(ds_archive_library, "archive_write_free");
    if (!ds_archive_write_free) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_free."); goto unavailable; }
    ds_archive_write_header = (__typeof__(ds_archive_write_header))dlsym(ds_archive_library, "archive_write_header");
    if (!ds_archive_write_header) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_header."); goto unavailable; }
    ds_archive_write_new = (__typeof__(ds_archive_write_new))dlsym(ds_archive_library, "archive_write_new");
    if (!ds_archive_write_new) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_new."); goto unavailable; }
    ds_archive_write_open_fd = (__typeof__(ds_archive_write_open_fd))dlsym(ds_archive_library, "archive_write_open_fd");
    if (!ds_archive_write_open_fd) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_open_fd."); goto unavailable; }
    ds_archive_write_set_format_7zip = (__typeof__(ds_archive_write_set_format_7zip))dlsym(ds_archive_library, "archive_write_set_format_7zip");
    ds_archive_write_set_format_pax_restricted = (__typeof__(ds_archive_write_set_format_pax_restricted))dlsym(ds_archive_library, "archive_write_set_format_pax_restricted");
    if (!ds_archive_write_set_format_pax_restricted) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_set_format_pax_restricted."); goto unavailable; }
    ds_archive_write_set_format_raw = (__typeof__(ds_archive_write_set_format_raw))dlsym(ds_archive_library, "archive_write_set_format_raw");
    ds_archive_write_set_format_zip = (__typeof__(ds_archive_write_set_format_zip))dlsym(ds_archive_library, "archive_write_set_format_zip");
    if (!ds_archive_write_set_format_zip) { snprintf(ds_archive_load_error, sizeof(ds_archive_load_error), "System archive library is missing archive_write_set_format_zip."); goto unavailable; }
    ds_archive_read_support_format_ar = (__typeof__(ds_archive_read_support_format_ar))dlsym(ds_archive_library, "archive_read_support_format_ar");
    ds_archive_read_support_format_cpio = (__typeof__(ds_archive_read_support_format_cpio))dlsym(ds_archive_library, "archive_read_support_format_cpio");
    ds_archive_read_support_format_iso9660 = (__typeof__(ds_archive_read_support_format_iso9660))dlsym(ds_archive_library, "archive_read_support_format_iso9660");
    ds_archive_read_support_format_xar = (__typeof__(ds_archive_read_support_format_xar))dlsym(ds_archive_library, "archive_read_support_format_xar");
    ds_archive_entry_perm = (__typeof__(ds_archive_entry_perm))dlsym(ds_archive_library, "archive_entry_perm");
    ds_archive_entry_set_symlink = (__typeof__(ds_archive_entry_set_symlink))dlsym(ds_archive_library, "archive_entry_set_symlink");
    ds_archive_entry_mtime = (__typeof__(ds_archive_entry_mtime))dlsym(ds_archive_library, "archive_entry_mtime");
    ds_archive_entry_mtime_nsec = (__typeof__(ds_archive_entry_mtime_nsec))dlsym(ds_archive_library, "archive_entry_mtime_nsec");
    ds_archive_entry_mtime_is_set = (__typeof__(ds_archive_entry_mtime_is_set))dlsym(ds_archive_library, "archive_entry_mtime_is_set");
    ds_archive_entry_set_mtime = (__typeof__(ds_archive_entry_set_mtime))dlsym(ds_archive_library, "archive_entry_set_mtime");
    ds_archive_format = (__typeof__(ds_archive_format))dlsym(ds_archive_library, "archive_format");
    ds_archive_ready = 1;
    return;
unavailable:
    dlclose(ds_archive_library);
    ds_archive_library = NULL;
}
#define archive_entry_filetype ds_archive_entry_filetype
#define archive_entry_free ds_archive_entry_free
#define archive_entry_hardlink ds_archive_entry_hardlink
#define archive_entry_new ds_archive_entry_new
#define archive_entry_pathname ds_archive_entry_pathname
#define archive_entry_set_filetype ds_archive_entry_set_filetype
#define archive_entry_set_pathname ds_archive_entry_set_pathname
#define archive_entry_set_perm ds_archive_entry_set_perm
#define archive_entry_set_size ds_archive_entry_set_size
#define archive_entry_size ds_archive_entry_size
#define archive_entry_symlink ds_archive_entry_symlink
#define archive_error_string ds_archive_error_string
#define archive_filter_code ds_archive_filter_code
#define archive_filter_count ds_archive_filter_count
#define archive_read_close ds_archive_read_close
#define archive_read_data ds_archive_read_data
#define archive_read_free ds_archive_read_free
#define archive_read_new ds_archive_read_new
#define archive_read_next_header ds_archive_read_next_header
#define archive_read_open_filename ds_archive_read_open_filename
#define archive_read_support_filter_all ds_archive_read_support_filter_all
#define archive_read_support_format_7zip ds_archive_read_support_format_7zip
#define archive_read_support_format_rar ds_archive_read_support_format_rar
#define archive_read_support_format_rar5 ds_archive_read_support_format_rar5
#define archive_read_support_format_raw ds_archive_read_support_format_raw
#define archive_read_support_format_tar ds_archive_read_support_format_tar
#define archive_read_support_format_zip ds_archive_read_support_format_zip
#define archive_write_add_filter_bzip2 ds_archive_write_add_filter_bzip2
#define archive_write_add_filter_gzip ds_archive_write_add_filter_gzip
#define archive_write_add_filter_xz ds_archive_write_add_filter_xz
#define archive_write_add_filter_zstd ds_archive_write_add_filter_zstd
#define archive_write_close ds_archive_write_close
#define archive_write_data ds_archive_write_data
#define archive_write_finish_entry ds_archive_write_finish_entry
#define archive_write_free ds_archive_write_free
#define archive_write_header ds_archive_write_header
#define archive_write_new ds_archive_write_new
#define archive_write_open_fd ds_archive_write_open_fd
#define archive_write_set_format_7zip ds_archive_write_set_format_7zip
#define archive_write_set_format_pax_restricted ds_archive_write_set_format_pax_restricted
#define archive_write_set_format_raw ds_archive_write_set_format_raw
#define archive_write_set_format_zip ds_archive_write_set_format_zip

#define archive_read_support_format_ar ds_archive_read_support_format_ar
#define archive_read_support_format_cpio ds_archive_read_support_format_cpio
#define archive_read_support_format_iso9660 ds_archive_read_support_format_iso9660
#define archive_read_support_format_xar ds_archive_read_support_format_xar
#define archive_entry_perm ds_archive_entry_perm
#define archive_entry_set_symlink ds_archive_entry_set_symlink
#define archive_entry_mtime ds_archive_entry_mtime
#define archive_entry_mtime_nsec ds_archive_entry_mtime_nsec
#define archive_entry_mtime_is_set ds_archive_entry_mtime_is_set
#define archive_entry_set_mtime ds_archive_entry_set_mtime
#define archive_format ds_archive_format
#define BYTE_LIMIT (UINT64_C(128)*1024*1024*1024)
#define ENTRY_LIMIT 500000
#define PATH_LIMIT 4096
#define DEPTH_LIMIT 64
static int fail(char *e,size_t n,const char *s) { if(e&&n) snprintf(e,n,"%s",s?s:"Archive operation failed."); return -1; }
static int cancelled(DSArchiveCancel c,void *p) { return c && c(p); }
/* libarchive uses the current C locale for filename transcoding. Swift's
   process locale may be C even on a UTF-8 filesystem. Scope UTF-8 to the worker
   thread; never change the application's global locale. */
static locale_t utf8_locale(void) {
    locale_t loc=newlocale(LC_CTYPE_MASK,"en_US.UTF-8",(locale_t)0);
    if(!loc)loc=newlocale(LC_CTYPE_MASK,"C.UTF-8",(locale_t)0);
    if(!loc)loc=newlocale(LC_CTYPE_MASK,"UTF-8",(locale_t)0);
    return loc;
}
static int archive_fail(struct archive *a,char *e,size_t n) { return fail(e,n,archive_error_string(a)); }
/* Only ordinary relative path components. Never follow archive links when writing. */
static int normalize(const char *in,char *out) {
    if(!in || *in=='/' || strlen(in)>=PATH_LIMIT) return -1;
    size_t pos=0; unsigned depth=0;
    while(*in) {
        const char *end=strchr(in,'/'); size_t len=end?(size_t)(end-in):strlen(in);
        if(len==2 && in[0]=='.' && in[1]=='.') return -1;
        if(len && !(len==1&&in[0]=='.')) {
            if(++depth>DEPTH_LIMIT || len>255 || pos+len+2>PATH_LIMIT) return -1;
            for(size_t i=0;i<len;i++) if((unsigned char)in[i]<32 || in[i]=='\\' || in[i]==':') return -1;
            if(pos) out[pos++]='/'; memcpy(out+pos,in,len); pos+=len;
        }
        if(!end) break; in=end+1;
    }
    out[pos]=0; return 0;
}
/* Preserve only simple relative symbolic links. No absolute paths or parent
   components, including in link chains. Files are always opened O_NOFOLLOW. */
static int safe_link(const char *target) {
    char normalized[PATH_LIMIT];
    return target && *target && normalize(target, normalized)==0 && *normalized;
}
static int space_ok(int fd,uint64_t extra) {
    struct statvfs v;
    if(fstatvfs(fd,&v)!=0) return 0;
    uint64_t unit=v.f_frsize?v.f_frsize:v.f_bsize;
    if(!unit)return 0;
    uint64_t reserve=UINT64_C(512)*1024*1024;
    /* Reserve 2% of volume capacity, bounded between 512 MiB and 4 GiB.
       Divide first to avoid overflowing on huge volumes. */
    uint64_t max_reserve=UINT64_C(4)*1024*1024*1024;
    uint64_t blocks=(uint64_t)v.f_blocks/50;
    uint64_t adaptive=blocks>max_reserve/unit?max_reserve:blocks*unit;
    if(adaptive>reserve)reserve=adaptive;
    if(extra>UINT64_MAX-reserve)return 0;
    uint64_t need=extra+reserve;
    return (uint64_t)v.f_bavail>=need/unit+(need%unit!=0);
}
/* Every directory is opened relative to a verified descriptor, not through a
   path that could traverse a symlink. Existing files are never overwritten. */
static int parent_fd(int root,char *path,char **leaf) {
    int fd=dup(root); if(fd<0)return -1;
    char *part=path,*slash;
    while((slash=strchr(part,'/'))) {
        *slash=0;
        if(mkdirat(fd,part,0700)<0 && errno!=EEXIST){close(fd);return -1;}
        int next=openat(fd,part,O_RDONLY|O_DIRECTORY|O_NOFOLLOW); close(fd);
        if(next<0)return -1; fd=next; part=slash+1;
    }
    *leaf=part; return fd;
}
static int extract_impl(const char *source,const char *directory,const char *raw_name,DSArchiveCancel cancel,void *context,char *error,size_t capacity) {
    struct archive *a=archive_read_new(); if(!a)return fail(error,capacity,"Cannot initialize archive reader.");
    int root=-1,fd=-1,parent=-1,result=-1; uint64_t bytes=0, next_space_check=0; unsigned count=0;
    char path[PATH_LIMIT]; char buffer[65536]; struct archive_entry *entry=NULL;
    archive_read_support_filter_all(a);
    if(raw_name&&*raw_name) {
        if (!archive_read_support_format_raw || archive_read_support_format_raw(a) != ARCHIVE_OK) { fail(error,capacity,"Single-file decompression is unavailable on this system."); goto done; }
    }
    else {
        archive_read_support_format_zip(a);
        archive_read_support_format_tar(a);
        if (archive_read_support_format_ar) archive_read_support_format_ar(a);
        if (archive_read_support_format_cpio) archive_read_support_format_cpio(a);
        if (archive_read_support_format_iso9660) archive_read_support_format_iso9660(a);
        if (archive_read_support_format_xar) archive_read_support_format_xar(a);
        if (archive_read_support_format_7zip) archive_read_support_format_7zip(a);
        if (archive_read_support_format_rar) archive_read_support_format_rar(a);
        if (archive_read_support_format_rar5) archive_read_support_format_rar5(a);
    }
    root=open(directory,O_RDONLY|O_DIRECTORY|O_NOFOLLOW); if(root<0){fail(error,capacity,strerror(errno));goto done;}
    if(!space_ok(root,0)){fail(error,capacity,"Insufficient available disk space (protected free-space reserve).");goto done;}
    if(archive_read_open_filename(a,source,sizeof(buffer))!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}
    for(;;){
        if(cancelled(cancel,context)){fail(error,capacity,"Cancelled.");goto done;}
        int r=archive_read_next_header(a,&entry); if(r==ARCHIVE_EOF)break;
        if(r!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}
        if(++count>ENTRY_LIMIT){fail(error,capacity,"Archive has too many entries (500,000 limit).");goto done;}
        if(count%128==0 && !space_ok(root,0)){fail(error,capacity,"Disk space reserve reached.");goto done;}
        int raw=raw_name&&*raw_name;
        if(raw && (archive_filter_count(a)<2 || archive_filter_code(a,0)==ARCHIVE_FILTER_NONE)){fail(error,capacity,"Not a supported compressed stream.");goto done;}
        const char *name=raw?raw_name:archive_entry_pathname(entry);
        mode_t type=raw?AE_IFREG:archive_entry_filetype(entry);
        /* ar members are regular files but libarchive reports filetype 0. */
        if(!type && archive_format && (archive_format(a)&ARCHIVE_FORMAT_BASE_MASK)==ARCHIVE_FORMAT_AR)type=AE_IFREG;
        const char *link=archive_entry_symlink(entry);
        if(normalize(name,path)<0 || archive_entry_hardlink(entry) || (type==AE_IFLNK ? !safe_link(link) : (link || (type!=AE_IFREG && type!=AE_IFDIR)))) {fail(error,capacity,"Unsafe path, link or special archive entry. No files were published.");goto done;}
        if(!*path){if(type==AE_IFDIR)continue;fail(error,capacity,"Empty archive filename.");goto done;}
        char *leaf=NULL; parent=parent_fd(root,path,&leaf); if(parent<0){fail(error,capacity,strerror(errno));goto done;}
        if(type==AE_IFDIR){
            if(mkdirat(parent,leaf,0700)<0 && errno!=EEXIST){fail(error,capacity,strerror(errno));goto done;}
            int check=openat(parent,leaf,O_RDONLY|O_DIRECTORY|O_NOFOLLOW);if(check<0){fail(error,capacity,"Conflicting directory entry.");goto done;}close(check);
        }else if(type==AE_IFLNK){
            if(symlinkat(link,parent,leaf)<0){fail(error,capacity,"Unsafe or duplicate symbolic link.");goto done;}
        }else{
            la_int64_t declared=archive_entry_size(entry);
            if(declared>0 && (uint64_t)declared>BYTE_LIMIT-bytes){fail(error,capacity,"Archive exceeds the 128 GiB expanded size limit.");goto done;}
            if(declared>0 && !space_ok(root,(uint64_t)declared)){fail(error,capacity,"Not enough free disk space for this entry.");goto done;}
            fd=openat(parent,leaf,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(fd<0){fail(error,capacity,"Duplicate filename or output could not be created.");goto done;}
            for(;;){
                if(cancelled(cancel,context)){fail(error,capacity,"Cancelled.");goto done;}
                la_ssize_t got=archive_read_data(a,buffer,sizeof(buffer));if(got==0)break;if(got<0){archive_fail(a,error,capacity);goto done;}
                if((uint64_t)got>BYTE_LIMIT-bytes){fail(error,capacity,"Archive exceeds the 128 GiB expanded size limit.");goto done;}bytes+=(uint64_t)got;
                if(bytes>=next_space_check){if(!space_ok(root,(uint64_t)got)){fail(error,capacity,"Disk space reserve reached.");goto done;}next_space_check=bytes+UINT64_C(8)*1024*1024;}
                size_t off=0;while(off<(size_t)got){ssize_t w=write(fd,buffer+off,(size_t)got-off);if(w<0&&errno==EINTR)continue;if(w<=0){fail(error,capacity,strerror(errno));goto done;}off+=(size_t)w;}
            }
            /* Retain ordinary read and executable bits; never restore setuid,
               setgid, sticky or group/world write bits. */
            if(archive_entry_perm && fchmod(fd,0600 | (archive_entry_perm(entry)&0155))<0){fail(error,capacity,strerror(errno));goto done;}
            if(archive_entry_mtime && archive_entry_mtime_nsec && archive_entry_mtime_is_set && archive_entry_mtime_is_set(entry)) {
                struct timespec ts[2]; ts[0].tv_sec=0; ts[0].tv_nsec=UTIME_OMIT;
                ts[1].tv_sec=archive_entry_mtime(entry); ts[1].tv_nsec=archive_entry_mtime_nsec(entry);
                if(futimens(fd,ts)<0){fail(error,capacity,strerror(errno));goto done;}
            }
            if(close(fd)<0){fd=-1;fail(error,capacity,strerror(errno));goto done;}fd=-1;
        }
        close(parent);parent=-1;
    }
    if(count==0){fail(error,capacity,"Archive is empty.");goto done;}
    if(archive_read_close(a)!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}result=0;
done:
    if(fd>=0)close(fd);if(parent>=0)close(parent);if(root>=0)close(root);archive_read_free(a);return result;
}
static int pack_entry(struct archive *a,const char *root,const char *relative,DSArchiveCancel c,void *p,char *e,size_t n,unsigned depth,int output_fd,uint64_t *since_check) {
    if(cancelled(c,p))return fail(e,n,"Cancelled.");if(depth>DEPTH_LIMIT)return fail(e,n,"Archive nesting limit exceeded.");
    char path[PATH_LIMIT*2];if(snprintf(path,sizeof(path),"%s/%s",root,relative)>=(int)sizeof(path))return fail(e,n,"Path too long.");
    struct stat st;if(lstat(path,&st)<0)return fail(e,n,strerror(errno));
    if(!S_ISDIR(st.st_mode)&&!S_ISREG(st.st_mode)&&!S_ISLNK(st.st_mode))return fail(e,n,"Unsupported file type.");
    struct archive_entry *entry=archive_entry_new();if(!entry)return fail(e,n,"Cannot allocate archive entry.");
    char normalized[PATH_LIMIT];
    if(normalize(relative,normalized)<0 || strcmp(relative,normalized)){archive_entry_free(entry);return fail(e,n,"Unsafe source filename.");}
    archive_entry_set_pathname(entry,relative);archive_entry_set_filetype(entry,S_ISDIR(st.st_mode)?AE_IFDIR:S_ISLNK(st.st_mode)?AE_IFLNK:AE_IFREG);
    archive_entry_set_perm(entry,S_ISLNK(st.st_mode)?0777:S_ISDIR(st.st_mode)?0755:0600|(st.st_mode&0155));archive_entry_set_size(entry,S_ISREG(st.st_mode)?st.st_size:0);
    if(archive_entry_set_mtime)archive_entry_set_mtime(entry,st.st_mtime,0);
    if(S_ISLNK(st.st_mode)){
        char target[PATH_LIMIT]; ssize_t len=readlink(path,target,sizeof(target)-1);
        if(len<=0 || len>=(ssize_t)sizeof(target)-1 || !archive_entry_set_symlink){archive_entry_free(entry);return fail(e,n,"Symbolic link cannot be preserved.");}
        target[len]=0;
        if(!safe_link(target)){archive_entry_free(entry);return fail(e,n,"Unsafe symbolic link target.");}
        archive_entry_set_symlink(entry,target);
    }
    if(archive_write_header(a,entry)!=ARCHIVE_OK){archive_entry_free(entry);return archive_fail(a,e,n);}archive_entry_free(entry);
    if(S_ISREG(st.st_mode)){
        int fd=open(path,O_RDONLY|O_NOFOLLOW);if(fd<0)return fail(e,n,strerror(errno));char buf[65536];int result=0;
        for(;;){if(cancelled(c,p)){result=fail(e,n,"Cancelled.");break;}ssize_t got=read(fd,buf,sizeof(buf));if(got<0&&errno==EINTR)continue;if(got<0){result=fail(e,n,strerror(errno));break;}if(!got)break;
            *since_check+=(uint64_t)got; if(*since_check>=UINT64_C(64)*1024*1024){*since_check=0;if(!space_ok(output_fd,0)){result=fail(e,n,"Disk space reserve reached.");break;}}
            size_t off=0;while(off<(size_t)got){la_ssize_t w=archive_write_data(a,buf+off,(size_t)got-off);if(w<=0){result=archive_fail(a,e,n);break;}off+=(size_t)w;}if(result)break;}
        close(fd);if(result)return result;
    }
    if(archive_write_finish_entry(a)!=ARCHIVE_OK)return archive_fail(a,e,n);
    if(S_ISDIR(st.st_mode)){
        DIR *d=opendir(path);if(!d)return fail(e,n,strerror(errno));struct dirent *ent;int result=0;
        while((ent=readdir(d))){if(!strcmp(ent->d_name,".")||!strcmp(ent->d_name,".."))continue;char child[PATH_LIMIT];if(snprintf(child,sizeof(child),"%s/%s",relative,ent->d_name)>=(int)sizeof(child)){result=fail(e,n,"Path too long.");break;}result=pack_entry(a,root,child,c,p,e,n,depth+1,output_fd,since_check);if(result)break;}
        closedir(d);return result;
    }return 0;
}
static int pack_impl(const char *directory,const char *output,const char *format,DSArchiveCancel cancel,void *context,char *error,size_t capacity) {
    struct archive *a=archive_write_new();if(!a)return fail(error,capacity,"Cannot initialize archive writer.");int result=-1,fd=-1,created=0;DIR *d=NULL;
    int raw=!strcmp(format,"gz")||!strcmp(format,"bz2")||!strcmp(format,"xz")||!strcmp(format,"zst");
    if ((raw && !archive_write_set_format_raw) || (!strcmp(format,"7z") && !archive_write_set_format_7zip) ||
        ((!strcmp(format,"gz")||!strcmp(format,"tar.gz")) && !archive_write_add_filter_gzip) ||
        ((!strcmp(format,"bz2")||!strcmp(format,"tar.bz2")) && !archive_write_add_filter_bzip2) ||
        ((!strcmp(format,"xz")||!strcmp(format,"tar.xz")) && !archive_write_add_filter_xz) ||
        ((!strcmp(format,"zst")||!strcmp(format,"tar.zst")) && !archive_write_add_filter_zstd)) {
        fail(error,capacity,"Selected archive format is unavailable on this system.");goto done;
    }
    int r=raw?archive_write_set_format_raw(a):!strcmp(format,"zip")?archive_write_set_format_zip(a):!strcmp(format,"7z")?archive_write_set_format_7zip(a):archive_write_set_format_pax_restricted(a);
    if(r!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}
    if(!strcmp(format,"gz")||!strcmp(format,"tar.gz"))r=archive_write_add_filter_gzip(a);
    else if(!strcmp(format,"bz2")||!strcmp(format,"tar.bz2"))r=archive_write_add_filter_bzip2(a);
    else if(!strcmp(format,"xz")||!strcmp(format,"tar.xz"))r=archive_write_add_filter_xz(a);
    else if(!strcmp(format,"zst")||!strcmp(format,"tar.zst"))r=archive_write_add_filter_zstd(a);
    else if(strcmp(format,"zip")&&strcmp(format,"7z")&&strcmp(format,"tar")){fail(error,capacity,"Unsupported output format.");goto done;}
    if(r!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}
    d=opendir(directory);if(!d){fail(error,capacity,strerror(errno));goto done;}
    if(raw){unsigned count=0;struct dirent *ent;while((ent=readdir(d))){if(!strcmp(ent->d_name,".")||!strcmp(ent->d_name,".."))continue;char path[PATH_LIMIT*2];struct stat st;if(snprintf(path,sizeof(path),"%s/%s",directory,ent->d_name)>=(int)sizeof(path)||lstat(path,&st)<0||!S_ISREG(st.st_mode)||++count>1){fail(error,capacity,"Single-file compression requires exactly one file and no folders. Choose TAR instead.");goto done;}}if(count!=1){fail(error,capacity,"Single-file compression requires exactly one file.");goto done;}rewinddir(d);}
    fd=open(output,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(fd<0){fail(error,capacity,strerror(errno));goto done;}created=1;
    if(!space_ok(fd,0)){fail(error,capacity,"Insufficient free disk space.");goto done;}
    if(archive_write_open_fd(a,fd)!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}
    uint64_t since_check=0; struct dirent *ent;while((ent=readdir(d))){if(!strcmp(ent->d_name,".")||!strcmp(ent->d_name,".."))continue;if(pack_entry(a,directory,ent->d_name,cancel,context,error,capacity,1,fd,&since_check))goto done;}
    if(cancelled(cancel,context)){fail(error,capacity,"Cancelled.");goto done;}
    if(archive_write_close(a)!=ARCHIVE_OK){archive_fail(a,error,capacity);goto done;}result=0;
done:
    if(d)closedir(d);archive_write_free(a);if(fd>=0)close(fd);if(result&&created)unlink(output);return result;
}

int ds_archive_extract(const char *source,const char *directory,const char *raw_name,DSArchiveCancel cancel,void *context,char *error,size_t capacity) {
    pthread_once(&ds_archive_once, ds_archive_load);
    if(!ds_archive_ready)return fail(error,capacity,ds_archive_load_error);
    locale_t loc=utf8_locale(); if(!loc)return fail(error,capacity,"UTF-8 locale unavailable.");
    locale_t previous=uselocale(loc); if(!previous){freelocale(loc);return fail(error,capacity,"Cannot set worker locale.");}
    int result=extract_impl(source,directory,raw_name,cancel,context,error,capacity);
    uselocale(previous);freelocale(loc);return result;
}
int ds_archive_pack(const char *directory,const char *output,const char *format,DSArchiveCancel cancel,void *context,char *error,size_t capacity) {
    pthread_once(&ds_archive_once, ds_archive_load);
    if(!ds_archive_ready)return fail(error,capacity,ds_archive_load_error);
    locale_t loc=utf8_locale(); if(!loc)return fail(error,capacity,"UTF-8 locale unavailable.");
    locale_t previous=uselocale(loc); if(!previous){freelocale(loc);return fail(error,capacity,"Cannot set worker locale.");}
    int result=pack_impl(directory,output,format,cancel,context,error,capacity);
    uselocale(previous);freelocale(loc);return result;
}

/* Preserve source quarantine on new outputs instead of silently dropping it.
 * Returns 0 when the source is not quarantined, 1 when copied/already present.
 * Never follow a symbolic link and never replace an existing quarantine tag. */
int ds_archive_copy_quarantine(const char *source,const char *output,char *error,size_t capacity) {
#ifdef __APPLE__
    const char *name="com.apple.quarantine";
    char value[65536];
    ssize_t size=getxattr(source,name,value,sizeof(value),0,XATTR_NOFOLLOW);
    if(size<0){if(errno==ENOATTR || errno==ENOTSUP)return 0;return fail(error,capacity,"Cannot read source quarantine metadata.");}
    if(setxattr(output,name,value,(size_t)size,0,XATTR_NOFOLLOW|XATTR_CREATE)<0 && errno!=EEXIST) return fail(error,capacity,"Cannot preserve quarantine on the destination filesystem.");
    return 1;
#else
    (void)source;(void)output;(void)error;(void)capacity;return 0;
#endif
}
