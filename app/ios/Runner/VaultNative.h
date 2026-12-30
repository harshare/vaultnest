// The C functions of app/rust/src/ios.rs. Only VaultNative.swift calls them.
//
// Rust relies on the sizes and on "nonnull" here: a pointer that breaks either
// reads or writes memory that isn't ours. Change both files together.

#ifndef VaultNative_h
#define VaultNative_h

#include <stdbool.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

// Every `buffer` has VAULTNEST_BUFFER_LEN bytes, `key` and ids have 32, and
// `name` has VAULTNEST_TEXT_LEN: UTF-8, filled up with zeros.
#define VAULTNEST_BUFFER_LEN 65536
#define VAULTNEST_TEXT_LEN 1024

// `read` returns how many bytes it wrote to `buffer`: 0 at the end, negative
// if it failed.
typedef struct {
  void *_Nullable context;
  int32_t (*read)(void *_Nullable context, uint8_t *buffer);
} VaultInput;

// `write` returns 0 if it kept the first `len` bytes of `buffer`.
typedef struct {
  void *_Nullable context;
  int32_t (*write)(void *_Nullable context, const uint8_t *buffer, int32_t len);
} VaultOutput;

// Rust calls these from any thread, for as long as the app runs. Both return
// 0 ok, 1 the key is lost, 2 it is unavailable. `mac` replaces the 32 bytes of
// `data`. Call this before the vaults are opened.
void vaultnest_set_hardware_key(int32_t (*ensure)(void),
                                int32_t (*mac)(uint8_t *data));
int32_t vaultnest_unlock_with_platform_key(const uint8_t *key);
int32_t vaultnest_enroll_platform_key(const uint8_t *key);
int64_t vaultnest_session(void);
int32_t vaultnest_import(int64_t session, const VaultInput *input,
                         const uint8_t *name, int32_t kind, int64_t created_at,
                         const uint8_t *_Nullable album,
                         const VaultInput *_Nullable thumbnail,
                         bool without_location, uint8_t *id);
// `sps_len` and `pps_len` are how many bytes of the arrays are used, and
// `sample_rate` is 0 for no sound. As `VideoFormat` in ios.rs.
#define VAULTNEST_PARAMETERS_LEN 256
typedef struct {
  int32_t width;
  int32_t height;
  int32_t rotation;
  int32_t sps_len;
  int32_t pps_len;
  int32_t sample_rate;
  int32_t channels;
  uint8_t sps[VAULTNEST_PARAMETERS_LEN];
  uint8_t pps[VAULTNEST_PARAMETERS_LEN];
  uint8_t audio_config[2];
} VaultVideoFormat;
// `location` has VAULTNEST_TEXT_LEN bytes, as `name`. `len` is how many bytes
// `data` gives.
int32_t vaultnest_start_recording(int64_t session, const uint8_t *name,
                                  int64_t created_at,
                                  const uint8_t *_Nullable album,
                                  const uint8_t *_Nullable location,
                                  const VaultInput *_Nullable thumbnail,
                                  const VaultVideoFormat *format);
int32_t vaultnest_record_sample(bool audio, const VaultInput *data,
                                uint64_t len, int64_t time_us, bool keyframe);
int32_t vaultnest_finish_recording(uint8_t *id);
void vaultnest_cancel_recording(void);
// `len` is how many bytes `photo` and `jpeg` give. The first returns the
// page's id, or a negated status code.
int32_t vaultnest_add_scan_page(int64_t session, const VaultInput *photo,
                                uint64_t len);
int32_t vaultnest_add_pdf_page(int64_t session, const VaultInput *jpeg,
                               uint64_t len);
int32_t vaultnest_import_pdf(int64_t session, const VaultInput *input,
                             const uint8_t *name, int64_t created_at,
                             uint8_t *id);
void vaultnest_clear_pdf(void);
// The first returns the size of the finished file, the second how many bytes it
// copied, 0 at the end. Both return a negated status code if they fail.
int64_t vaultnest_share_copy(uint32_t copy, int64_t token, bool pdf);
int32_t vaultnest_read_shared(int64_t token, uint64_t position,
                              uint8_t *buffer);
void vaultnest_withdraw_copy(int64_t token);
int32_t vaultnest_export(const uint8_t *id, const VaultOutput *output);
int32_t vaultnest_read_at(const uint8_t *id, uint64_t position, uint8_t *buffer,
                          int32_t size);
int64_t vaultnest_item_size(const uint8_t *id);

// Backup storage, as `VaultRemote` in ios.rs. Texts and `root` have
// VAULTNEST_TEXT_LEN bytes, as `name`. Results are 0 or a `BackupFailure`.
typedef struct {
  void *_Nullable context;
  int32_t (*list)(void *_Nullable context);
  // 1 if there was another file, 0 after the last one.
  int32_t (*next)(void *_Nullable context, uint8_t *id, uint8_t *name,
                  uint64_t *size);
  int32_t (*upload)(void *_Nullable context, const uint8_t *name,
                    const uint8_t *path);
  int32_t (*download)(void *_Nullable context, const uint8_t *id,
                      const uint8_t *path, uint64_t max);
  int32_t (*remove)(void *_Nullable context, const uint8_t *id);
  void (*progress)(void *_Nullable context, uint64_t done, uint64_t total);
  bool (*cancelled)(void *_Nullable context);
} VaultRemote;
int32_t vaultnest_backup_needs(const uint8_t *root);
// These return a negated `BackupFailure` if they fail.
int32_t vaultnest_run_backup(const uint8_t *root, bool metered,
                             const VaultRemote *remote);
int32_t vaultnest_fetch_backups(const uint8_t *root, const VaultRemote *remote);
int32_t vaultnest_download_backup(const VaultRemote *remote);

#pragma clang assume_nonnull end

#endif
