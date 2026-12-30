#ifndef LIDKEEP_CORE_H
#define LIDKEEP_CORE_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- SMC Lid Detection ----
// Returns: 1 = closed, 0 = open, -1 = unavailable (desktop/VM)
int32_t lk_smc_lid_closed(void);

// ---- Display Backlight (DisplayServices via dlopen) ----
// Returns 0 on success, -1 on failure. Writes brightness [0.0..1.0] into out_val.
int32_t lk_display_get_brightness(float *out_val);
int32_t lk_display_set_brightness(float val);

// ---- Native IOKit Power Assertions (replaces /usr/bin/caffeinate subprocess) ----
// kind: 0 = PreventUserIdleDisplaySleep (-d), 1 = PreventUserIdleSystemSleep (-i), 2 = PreventSystemSleep (-s)
// Returns assertion ID (> 0) on success, 0 on failure.
uint32_t lk_power_assertion_create(uint32_t kind, const char *reason_utf8);
int32_t  lk_power_assertion_release(uint32_t assertion_id);

// ---- Native IOPS Battery Status ----
typedef struct {
    int32_t percentage;      // 0..100, or -1 if unavailable
    int32_t on_ac;           // 1 = AC power, 0 = battery, -1 = unknown
    int32_t is_charging;     // 1 = charging, 0 = not charging
} lk_battery_info_t;

int32_t lk_battery_status(lk_battery_info_t *out_info);

// ---- Process Ownership & Fast In-Process Detection (replaces pgrep/ps) ----
bool    lk_proc_is_our_executable(int32_t pid);
bool    lk_proc_is_probably_ours(int32_t pid);
bool    lk_proc_is_caffeinate(int32_t pid);
int32_t lk_proc_ppid(int32_t pid);
bool    lk_proc_wait_exit(int32_t pid, int32_t timeout_ms);
// Returns bitmask or count of running third-party remote desktop / screen apps (ToDesk, Sunlogin, AnyDesk, TeamViewer, etc.)
int32_t lk_proc_detect_remote_apps(char *out_buf, size_t out_cap);

// ---- Fault-Tolerant State & Atomic 0600 Persistence ----
typedef struct {
    bool   lid_awake;
    double last_update_check_at;
} lk_runtime_state_t;

int32_t lk_runtime_load(const char *data_dir_utf8, lk_runtime_state_t *out_state);
int32_t lk_runtime_save(const char *data_dir_utf8, const lk_runtime_state_t *state);

// ---- Core Version ----
const char *lk_core_version(void);

#ifdef __cplusplus
}
#endif

#endif // LIDKEEP_CORE_H
