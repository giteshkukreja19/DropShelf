#ifndef DS_ARCHIVE_BRIDGE_H
#define DS_ARCHIVE_BRIDGE_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef int (*DSArchiveCancel)(void *);
/* Destination must be a freshly created, private empty directory. */
int ds_archive_extract(const char *source, const char *directory, const char *raw_name, DSArchiveCancel cancel, void *context, char *error, size_t capacity);
/* Source is the private tree produced by ds_archive_extract. Output must not exist. */
int ds_archive_pack(const char *directory, const char *output, const char *format, DSArchiveCancel cancel, void *context, char *error, size_t capacity);
int ds_archive_copy_quarantine(const char *source, const char *output, char *error, size_t capacity);
#ifdef __cplusplus
}
#endif
#endif
