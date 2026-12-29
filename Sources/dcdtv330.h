/*
 * DCDTV330 userspace driver for macOS (Tahoe / IOKit USB)
 *
 * Protocol ported from the Linux dvb-usb dcdtv330 + admtv102 + lgs8gxx drivers.
 * This is a userspace USB driver (not a DriverKit dext / kext).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef DCDTV330_H
#define DCDTV330_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DCDTV330_VID_COLD   0x04b4u  /* Cypress before firmware */
#define DCDTV330_PID        0x1206u
#define DCDTV330_VID_WARM   0x695cu  /* Opera1 / after firmware */

#define DCDTV330_DEFAULT_FW "dvb-usb-dcdtv330-01.fw"

typedef struct dcdtv330_device dcdtv330_device;

typedef struct dcdtv330_status {
	bool signal;
	bool carrier;
	bool viterbi;
	bool sync;
	bool lock;
	uint16_t strength; /* 0..65535 */
	uint16_t snr;      /* relative */
	uint32_t ber;      /* approx percent * scale from demod */
} dcdtv330_status;

typedef enum dcdtv330_log_level {
	DCDTV330_LOG_ERROR = 0,
	DCDTV330_LOG_INFO  = 1,
	DCDTV330_LOG_DEBUG = 2
} dcdtv330_log_level;

void dcdtv330_set_log_level(dcdtv330_log_level level);

/* Find and open first matching stick (cold or warm). Returns NULL on failure. */
dcdtv330_device *dcdtv330_open(void);

/* Open by explicit VID/PID (e.g. after re-enumeration). */
dcdtv330_device *dcdtv330_open_vid_pid(uint16_t vid, uint16_t pid);

void dcdtv330_close(dcdtv330_device *dev);

bool dcdtv330_is_warm(const dcdtv330_device *dev);
uint16_t dcdtv330_vendor_id(const dcdtv330_device *dev);
uint16_t dcdtv330_product_id(const dcdtv330_device *dev);

/*
 * Load Cypress FX2 firmware (hexline format used by Linux dvb-usb).
 * Device typically re-enumerates as warm VID after success; reopen afterwards.
 */
int dcdtv330_load_firmware(dcdtv330_device *dev, const char *firmware_path);

/* Initialize demod + tuner after warm open. */
int dcdtv330_init_frontend(dcdtv330_device *dev);

/*
 * Tune DTMB/DMB-TH center frequency.
 * freq_hz: e.g. 746000000
 * bandwidth_hz: typically 8000000
 */
int dcdtv330_tune(dcdtv330_device *dev, uint32_t freq_hz, uint32_t bandwidth_hz);

int dcdtv330_get_status(dcdtv330_device *dev, dcdtv330_status *out);

/*
 * Read MPEG-TS from bulk IN endpoint.
 * Returns bytes read (>0), 0 on timeout, or negative errno-style code.
 */
int dcdtv330_read_ts(dcdtv330_device *dev, uint8_t *buf, size_t len, uint32_t timeout_ms);

/* Low-level helpers (optional). */
int dcdtv330_i2c_write(dcdtv330_device *dev, uint8_t addr7, const uint8_t *data, size_t len);
int dcdtv330_i2c_read(dcdtv330_device *dev, uint8_t addr7, uint8_t *data, size_t len);

const char *dcdtv330_strerror(int err);

#ifdef __cplusplus
}
#endif

#endif /* DCDTV330_H */
