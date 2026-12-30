#include "Clibgit2Sys.h"
#include <git2/sys/config.h>
#include <git2/sys/filter.h>
#include <git2/sys/repository.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int clibgit2_repository_set_index(git_repository *repository, git_index *index) {
    return git_repository_set_index(repository, index);
}

// Status reads need Unicode normalization without migrating .git/config. A
// foreground refresh may run while another workflow holds a reviewed snapshot.
// Preserve the repository's effective settings and add a read-only override
// that lives only as long as this repository handle.
int clibgit2_repository_use_readonly_unicode_config(git_repository *repository) {
    git_config *config = NULL;
    git_config *effective_snapshot = NULL;
    git_config_backend *backend = NULL;
    const char *override = "[core]\nprecomposeunicode = true\n";
    int result = git_repository_config(&config, repository);
    if (result < 0) goto cleanup;

    result = git_config_backend_from_string(&backend, override, strlen(override), NULL);
    if (result < 0) goto cleanup;

    result = git_config_add_backend(config, backend, GIT_CONFIG_LEVEL_APP, repository, 0);
    if (result < 0) goto cleanup;
    backend = NULL; // The config owns the backend after a successful add.

    // Snapshot the memory override before any getter is called. libgit2 1.9.2's
    // memory getter does not retain its shared entry list, while the immutable
    // snapshot backend provides correctly owned entries to status reads.
    result = git_config_snapshot(&effective_snapshot, config);
    if (result < 0) goto cleanup;
    result = git_repository_set_config(repository, effective_snapshot);

cleanup:
    if (backend) backend->free(backend);
    git_config_free(effective_snapshot);
    git_config_free(config);
    return result;
}

// libgit2's line-ending ("crlf") filter loads a whole file, and holds about
// three times its size, even when it then leaves the bytes alone. With
// `* text=auto` that applies to every file a status scan has to hash, and one
// large binary could get the app terminated (issue #520). For large files,
// read the file in chunks first and drop the filter when it would not change
// anything; libgit2 then hashes the file as a stream. Files that do need
// converting, and every case not proven here, still go through libgit2.
static const off_t large_file_size = 16 * 1024 * 1024;
static const size_t scan_chunk_size = 256 * 1024;
static git_filter_check_fn original_crlf_check;
static pthread_once_t init_once = PTHREAD_ONCE_INIT;

// Whether the filter's "text=auto" rules apply, which never convert a file
// containing a NUL byte. attr_values follow the filter's "crlf eol text".
static bool converts_only_detected_text(const char **values) {
    if (!values) return false;
    if (git_attr_value(values[2]) == GIT_ATTR_VALUE_STRING) return strcmp(values[2], "auto") == 0;
    // No attribute at all: the filter is active because of core.autocrlf.
    return git_attr_value(values[0]) == GIT_ATTR_VALUE_UNSPECIFIED
        && git_attr_value(values[1]) == GIT_ATTR_VALUE_UNSPECIFIED
        && git_attr_value(values[2]) == GIT_ATTR_VALUE_UNSPECIFIED;
}

static bool large_file_needs_no_conversion(const git_filter_source *source, const char **values) {
    if (git_filter_source_mode(source) != GIT_FILTER_TO_ODB) return false;
    const char *root = git_repository_workdir(git_filter_source_repo(source));
    const char *path = git_filter_source_path(source);
    if (!root || !path || path[0] == '/') return false;

    // Without ALLOW_UNSAFE, core.safecrlf may have to reject a file that needs
    // no conversion, so only a binary file is decided here.
    const bool without_crlf_is_enough = (git_filter_source_flags(source) & GIT_FILTER_ALLOW_UNSAFE) != 0;
    const bool nul_is_enough = converts_only_detected_text(values);
    if (!without_crlf_is_enough && !nul_is_enough) return false;

    size_t length = strlen(root) + strlen(path) + 1;
    char *full_path = malloc(length);
    if (!full_path) return false;
    strlcpy(full_path, root, length);
    strlcat(full_path, path, length);
    int file = open(full_path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    free(full_path);
    if (file < 0) return false;

    bool result = false;
    struct stat status;
    char *chunk = NULL;
    if (fstat(file, &status) != 0 || !S_ISREG(status.st_mode) || status.st_size < large_file_size) goto cleanup;
    chunk = malloc(scan_chunk_size);
    if (!chunk) goto cleanup;

    bool found_crlf = false;
    bool previous_was_cr = false;
    for (;;) {
        ssize_t count = read(file, chunk, scan_chunk_size);
        if (count < 0) goto cleanup;
        if (count == 0) break;
        if (nul_is_enough && memchr(chunk, 0, (size_t)count)) {
            result = true;
            goto cleanup;
        }
        if (!found_crlf) {
            found_crlf = (previous_was_cr && chunk[0] == '\n') || memmem(chunk, (size_t)count, "\r\n", 2);
            previous_was_cr = chunk[count - 1] == '\r';
        }
        if (found_crlf && !nul_is_enough) goto cleanup;
    }
    result = without_crlf_is_enough && !found_crlf;

cleanup:
    free(chunk);
    close(file);
    return result;
}

static int crlf_check(git_filter *self, void **payload, const git_filter_source *source, const char **values) {
    int result = original_crlf_check(self, payload, source, values);
    if (result != 0 || !large_file_needs_no_conversion(source, values)) return result;
    if (self->cleanup) self->cleanup(self, *payload);
    *payload = NULL;
    return GIT_PASSTHROUGH;
}

static void install_crlf_check(void) {
    git_filter *filter = git_filter_lookup(GIT_FILTER_CRLF);
    if (!filter || !filter->check) return;
    original_crlf_check = filter->check;
    filter->check = crlf_check;
}

int clibgit2_init(void) {
    int result = git_libgit2_init();
    if (result > 0) pthread_once(&init_once, install_crlf_check);
    return result;
}
