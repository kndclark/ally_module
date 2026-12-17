// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * ROG Ally joystick-ring and Xbox-button LED controls, for use beside the
 * stock hid-asus-ally driver.
 *
 * SteamOS 3.11 drives the controller itself: buttons, remapping, trigger
 * haptics. Its LED is a plain multicolor device without the hardware effects,
 * under a name Steam's LED panel does not look for, and it has no control for
 * the Xbox button's LED. This module adds those two and nothing else.
 *
 * It is not a HID driver. It waits for hid-asus-ally to bind the controller's
 * configuration interface, registers its LED devices there, and talks to the
 * MCU through the transport the stock driver holds open. It never touches the
 * stock driver's data, and removes itself before that driver unbinds.
 *
 * When the full out-of-tree hid-asus from this repository owns the interface
 * instead, that driver provides the same LEDs and this module does nothing.
 */

#include <linux/cleanup.h>
#include <linux/device.h>
#include <linux/dmi.h>
#include <linux/hid.h>
#include <linux/kstrtox.h>
#include <linux/led-class-multicolor.h>
#include <linux/leds.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/suspend.h>
#include <linux/sysfs.h>
#include <linux/usb.h>
#include <linux/workqueue.h>

#define ALLY_VENDOR_ID			0x0b05
#define ALLY_PRODUCT_ID			0x1abe
#define ALLY_X_PRODUCT_ID		0x1b4c

/* The interface that carries the LED and gamepad configuration reports. */
#define ALLY_CFG_INTERFACE		2
#define ALLY_STOCK_MODULE		"hid_asus_ally"

#define ALLY_REPORT_SIZE		64
#define ALLY_REPORT_ID			0x5a
#define ALLY_LED_REPORT_ID		0x5d

/* Aura commands, shared with ASUS laptop keyboards */
#define AURA_CMD_EFFECT			0xb3
#define AURA_CMD_APPLY			0xb4
#define AURA_CMD_SET			0xb5
#define AURA_ZONE_ALL			0x00

#define AURA_SPEED_SLOW			0xe1
#define AURA_SPEED_MED			0xeb
#define AURA_SPEED_FAST			0xf5

#define AURA_LEVEL_MAX			3
#define AURA_LEVEL_UNKNOWN		0xff

/* Controller commands, behind feature page 0xd1 */
#define ALLY_PAGE			0xd1
#define ALLY_CMD_LED_POWER		0x09
#define ALLY_CMD_LOGO_LEVEL		0x20
#define ALLY_CMD_LOGO_EFFECT		0x21

#define ALLY_LOGO_MAX_LEVEL		3

/* Coalesce bursts of sysfs writes: the MCU misbehaves under a flood. */
#define ALLY_UPDATE_DELAY_MS		30
/* hid-asus-ally queues LED writes of its own from probe; go after them. */
#define ALLY_BIND_DELAY_MS		300
/* The MCU ignores LED commands for a while after it wakes. */
#define ALLY_RESUME_DELAY_MS		1500

/*
 * Which system states the MCU keeps its LEDs lit in. Per asusctl: bit 0 boot,
 * bit 1 awake, bit 2 sleep, bit 3 shutdown. The Xbox button's LED stays dark
 * until some bit the firmware leaves clear is set. 0xff is known to light it;
 * which bit does is not known. The default leaves out only the sleep bit, so
 * the rings do not animate while the system is suspended.
 */
static unsigned char led_power_mask = 0xfb;
module_param(led_power_mask, byte, 0444);
MODULE_PARM_DESC(led_power_mask,
		 "LED power-state flags sent on Xbox boards (default 0xfb; 0xff adds the sleep animation)");

struct ally_effect {
	const char *name;
	const char *alias;
	u8 wire;
	bool has_speed;
	bool xbox_only;
};

/*
 * The names follow Steam's LED panel, which only offers the controls of
 * effects it knows by name.
 */
static const struct ally_effect ally_effects[] = {
	{ "monocolor",	"static",	0x00, false, false },
	{ "breathe",	"breathing",	0x01, true,  false },
	{ "chroma",	"color_cycle",	0x02, true,  false },
	{ "rainbow",	NULL,		0x03, true,  false },
	{ "strobe",	NULL,		0x0a, false, false },
	{ "reactive",	NULL,		0x0e, true,  true },
};

#define ALLY_EFFECT_STATIC		0
#define ALLY_EFFECT_BREATHE		1

/*
 * What userspace last asked for. Kept outside the per-device data so that it
 * survives a USB reset or a rebind of the stock driver.
 */
struct ally_led_state {
	/* joystick rings */
	u8 effect;		/* index into ally_effects */
	u8 speed;		/* 0-100 */
	u8 brightness;		/* 0-100 */
	bool reverse;
	bool enabled;
	u8 intensity[3];	/* as written by userspace */
	u8 color[3];		/* intensity scaled by brightness */
	/* Xbox button */
	u8 logo_level;
	u8 logo_effect;
	u8 logo_speed;
};

/* The rings stay dark until userspace asks for a color. */
static struct ally_led_state ally_state = {
	.effect = ALLY_EFFECT_STATIC,
	.speed = 50,
	.brightness = 100,
	.enabled = true,
	.logo_effect = 0x00,
	.logo_speed = 0x08,
};

struct ally_rgb {
	struct hid_device *hdev;
	struct mutex io_lock;		/* keeps multi-report sequences whole */
	struct delayed_work work;

	/* protected by ally_state_lock */
	bool removed;
	bool rings_dirty;
	bool logo_dirty;
	bool power_dirty;
	bool resync;

	u8 last_level;			/* work function only */
	bool has_logo;
	struct led_classdev_mc rings;
	struct mc_subled subleds[3];
	struct led_classdev logo;
};

static DEFINE_SPINLOCK(ally_state_lock);

/*
 * The attached controller. ally_attach_lock nests inside the HID device's
 * device_lock(), which the driver core holds around the bus notifier.
 */
static DEFINE_MUTEX(ally_attach_lock);
static struct ally_rgb *ally_rgb;
static bool ally_exiting;

static bool ally_is_xbox_board(void)
{
	return dmi_match(DMI_BOARD_NAME, "RC73XA") ||
	       dmi_match(DMI_BOARD_NAME, "RC74XA");
}

/* ---- transport ---------------------------------------------------------- */

static int ally_set_feature(struct hid_device *hdev, const u8 *data, size_t len)
{
	u8 *buf __free(kfree) = kzalloc(ALLY_REPORT_SIZE, GFP_KERNEL);
	int ret;

	if (!buf)
		return -ENOMEM;

	memcpy(buf, data, len);
	ret = hid_hw_raw_request(hdev, buf[0], buf, ALLY_REPORT_SIZE,
				 HID_FEATURE_REPORT, HID_REQ_SET_REPORT);

	return ret < 0 ? ret : 0;
}

static int ally_set_output(struct hid_device *hdev, const u8 *data, size_t len)
{
	u8 *buf __free(kfree) = kzalloc(ALLY_REPORT_SIZE, GFP_KERNEL);
	int ret;

	if (!buf)
		return -ENOMEM;

	memcpy(buf, data, len);
	ret = hid_hw_output_report(hdev, buf, ALLY_REPORT_SIZE);
	if (ret == -ENOSYS)
		ret = hid_hw_raw_request(hdev, buf[0], buf, ALLY_REPORT_SIZE,
					 HID_OUTPUT_REPORT, HID_REQ_SET_REPORT);

	return ret < 0 ? ret : 0;
}

/* ---- joystick rings ----------------------------------------------------- */

static u8 ally_speed_to_wire(const struct ally_effect *effect, u8 speed)
{
	if (!effect->has_speed)
		return 0;
	if (speed <= 33)
		return AURA_SPEED_SLOW;
	if (speed <= 66)
		return AURA_SPEED_MED;
	return AURA_SPEED_FAST;
}

/*
 * The MCU has four brightness levels. A solid color is dimmed in its RGB
 * values instead, which is smoother, so it always runs at the top level.
 */
static u8 ally_ring_level(const struct ally_led_state *state)
{
	if (state->effect == ALLY_EFFECT_STATIC)
		return AURA_LEVEL_MAX;
	if (!state->enabled || !state->brightness)
		return 0;
	if (state->brightness <= 33)
		return 1;
	if (state->brightness <= 66)
		return 2;
	return AURA_LEVEL_MAX;
}

static int ally_send_ring_effect(struct ally_rgb *rgb,
				 const struct ally_led_state *state)
{
	const struct ally_effect *effect = &ally_effects[state->effect];
	const u8 config[] = {
		ALLY_REPORT_ID, AURA_CMD_EFFECT, AURA_ZONE_ALL, effect->wire,
		state->enabled ? state->color[0] : 0,
		state->enabled ? state->color[1] : 0,
		state->enabled ? state->color[2] : 0,
		ally_speed_to_wire(effect, state->speed),
		state->reverse,
		state->effect == ALLY_EFFECT_BREATHE,
	};
	const u8 set[] = { ALLY_REPORT_ID, AURA_CMD_SET };
	int ret;

	ret = ally_set_feature(rgb->hdev, config, sizeof(config));
	if (ret)
		return ret;

	return ally_set_feature(rgb->hdev, set, sizeof(set));
}

static int ally_send_ring_level(struct ally_rgb *rgb, u8 level)
{
	u8 buf[] = { ALLY_REPORT_ID, 0xba, 0xc5, 0xc4, level };
	int ret;

	/* The level may be kept in flash, so only write it when it changes. */
	if (level == rgb->last_level)
		return 0;

	ret = ally_set_feature(rgb->hdev, buf, sizeof(buf));
	if (ret)
		return ret;

	rgb->last_level = level;

	buf[0] = ALLY_LED_REPORT_ID;
	ret = ally_set_feature(rgb->hdev, buf, sizeof(buf));
	if (ally_set_output(rgb->hdev, buf, sizeof(buf)))
		hid_dbg(rgb->hdev, "LED level output report not accepted\n");

	return ret;
}

/* ---- Xbox button -------------------------------------------------------- */

static int ally_send_logo_power(struct ally_rgb *rgb)
{
	const u8 buf[] = {
		ALLY_REPORT_ID, ALLY_PAGE, ALLY_CMD_LED_POWER, 0x01,
		led_power_mask,
	};

	return ally_set_feature(rgb->hdev, buf, sizeof(buf));
}

static int ally_send_logo_effect(struct ally_rgb *rgb, u8 effect, u8 speed)
{
	const u8 buf[] = {
		ALLY_REPORT_ID, ALLY_PAGE, ALLY_CMD_LOGO_EFFECT, 0x02,
		effect, speed,
	};

	return ally_set_feature(rgb->hdev, buf, sizeof(buf));
}

static int ally_send_logo_level(struct ally_rgb *rgb, u8 level)
{
	const u8 buf[] = {
		ALLY_LED_REPORT_ID, ALLY_PAGE, ALLY_CMD_LOGO_LEVEL, 0x01,
		level,
	};

	/* Only accepted on the interrupt OUT endpoint. */
	return ally_set_output(rgb->hdev, buf, sizeof(buf));
}

/* ---- deferred updates --------------------------------------------------- */

static void ally_rgb_work_fn(struct work_struct *work)
{
	struct ally_rgb *rgb = container_of(to_delayed_work(work),
					    struct ally_rgb, work);
	bool rings, logo, power, resync;
	struct ally_led_state state;
	int ret = 0;

	guard(mutex)(&rgb->io_lock);

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		if (rgb->removed)
			return;
		state = ally_state;
		rings = rgb->rings_dirty;
		logo = rgb->logo_dirty;
		power = rgb->power_dirty;
		resync = rgb->resync;
		rgb->rings_dirty = false;
		rgb->logo_dirty = false;
		rgb->power_dirty = false;
		rgb->resync = false;
	}

	if (resync)
		rgb->last_level = AURA_LEVEL_UNKNOWN;

	if (rings) {
		ret = ally_send_ring_effect(rgb, &state);
		if (!ret)
			ret = ally_send_ring_level(rgb, ally_ring_level(&state));
		if (ret)
			hid_err(rgb->hdev, "joystick ring LED update failed: %d\n", ret);
	}

	if (!rgb->has_logo)
		return;

	if (power) {
		ret = ally_send_logo_power(rgb);
		if (ret)
			hid_warn(rgb->hdev, "LED power flags not accepted: %d\n", ret);
	}

	if (logo) {
		ret = ally_send_logo_effect(rgb, state.logo_effect, state.logo_speed);
		if (!ret)
			ret = ally_send_logo_level(rgb, state.logo_level);
		if (ret)
			hid_warn(rgb->hdev, "Xbox button LED update failed: %d\n", ret);
	}
}

/* Caller holds ally_state_lock. */
static void ally_queue_rings(struct ally_rgb *rgb)
{
	lockdep_assert_held(&ally_state_lock);

	if (rgb->removed)
		return;

	rgb->rings_dirty = true;
	/* Freezable: no LED traffic while the controller is suspended. */
	queue_delayed_work(system_freezable_wq, &rgb->work,
			   msecs_to_jiffies(ALLY_UPDATE_DELAY_MS));
}

/* Send everything again, because the MCU or the stock driver changed it. */
static void ally_queue_resync(struct ally_rgb *rgb, bool power,
			      unsigned int delay_ms)
{
	guard(spinlock_irqsave)(&ally_state_lock);

	if (rgb->removed)
		return;

	rgb->rings_dirty = true;
	rgb->logo_dirty = true;
	rgb->power_dirty |= power;
	rgb->resync = true;
	mod_delayed_work(system_freezable_wq, &rgb->work,
			 msecs_to_jiffies(delay_ms));
}

/* ---- joystick ring LED device ------------------------------------------- */

static struct ally_rgb *ally_rgb_from_rings(struct device *dev)
{
	struct led_classdev *cdev = dev_get_drvdata(dev);

	return container_of(lcdev_to_mccdev(cdev), struct ally_rgb, rings);
}

static void ally_rings_brightness_set(struct led_classdev *cdev,
				      enum led_brightness brightness)
{
	struct led_classdev_mc *mc = lcdev_to_mccdev(cdev);
	struct ally_rgb *rgb = container_of(mc, struct ally_rgb, rings);
	int i;

	guard(spinlock_irqsave)(&ally_state_lock);

	/* Unregistering turns the LED off; do not record that as a request. */
	if (rgb->removed)
		return;

	led_mc_calc_color_components(mc, brightness);
	ally_state.brightness = brightness;
	for (i = 0; i < ARRAY_SIZE(rgb->subleds); i++) {
		ally_state.intensity[i] = min(rgb->subleds[i].intensity, 255);
		ally_state.color[i] = min(rgb->subleds[i].brightness, 255);
	}
	ally_queue_rings(rgb);
}

static bool ally_effect_supported(const struct ally_effect *effect)
{
	return !effect->xbox_only || ally_is_xbox_board();
}

static ssize_t effect_show(struct device *dev, struct device_attribute *attr,
			   char *buf)
{
	return sysfs_emit(buf, "%s\n", ally_effects[READ_ONCE(ally_state.effect)].name);
}

static ssize_t effect_store(struct device *dev, struct device_attribute *attr,
			    const char *buf, size_t count)
{
	const struct ally_effect *effect;
	int i;

	for (i = 0; i < ARRAY_SIZE(ally_effects); i++) {
		effect = &ally_effects[i];
		if (sysfs_streq(buf, effect->name) ||
		    (effect->alias && sysfs_streq(buf, effect->alias)))
			break;
	}
	if (i == ARRAY_SIZE(ally_effects) || !ally_effect_supported(effect))
		return -EINVAL;

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		ally_state.effect = i;
		ally_queue_rings(ally_rgb_from_rings(dev));
	}

	return count;
}
static DEVICE_ATTR_RW(effect);

static ssize_t effect_index_show(struct device *dev,
				 struct device_attribute *attr, char *buf)
{
	int i, len = 0;

	for (i = 0; i < ARRAY_SIZE(ally_effects); i++) {
		if (!ally_effect_supported(&ally_effects[i]))
			continue;
		len += sysfs_emit_at(buf, len, "%s%s", len ? " " : "",
				     ally_effects[i].name);
	}

	return len + sysfs_emit_at(buf, len, "\n");
}
static DEVICE_ATTR_RO(effect_index);

static ssize_t speed_show(struct device *dev, struct device_attribute *attr,
			  char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(ally_state.speed));
}

static ssize_t speed_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	u8 speed;
	int ret;

	ret = kstrtou8(buf, 0, &speed);
	if (ret)
		return ret;
	if (speed > 100)
		return -EINVAL;

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		ally_state.speed = speed;
		ally_queue_rings(ally_rgb_from_rings(dev));
	}

	return count;
}
static DEVICE_ATTR_RW(speed);

static ssize_t speed_range_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "0-100\n");
}
static DEVICE_ATTR_RO(speed_range);

static ssize_t enabled_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	return sysfs_emit(buf, "%u\n", READ_ONCE(ally_state.enabled));
}

static ssize_t enabled_store(struct device *dev, struct device_attribute *attr,
			     const char *buf, size_t count)
{
	bool enabled;
	int ret;

	ret = kstrtobool(buf, &enabled);
	if (ret)
		return ret;

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		ally_state.enabled = enabled;
		ally_queue_rings(ally_rgb_from_rings(dev));
	}

	return count;
}
static DEVICE_ATTR_RW(enabled);

static ssize_t enabled_index_show(struct device *dev,
				  struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "0 1\n");
}
static DEVICE_ATTR_RO(enabled_index);

static ssize_t direction_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	return sysfs_emit(buf, "%s\n",
			  READ_ONCE(ally_state.reverse) ? "reverse" : "forward");
}

static ssize_t direction_store(struct device *dev,
			       struct device_attribute *attr,
			       const char *buf, size_t count)
{
	bool reverse;

	if (sysfs_streq(buf, "forward"))
		reverse = false;
	else if (sysfs_streq(buf, "reverse"))
		reverse = true;
	else
		return -EINVAL;

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		ally_state.reverse = reverse;
		ally_queue_rings(ally_rgb_from_rings(dev));
	}

	return count;
}
static DEVICE_ATTR_RW(direction);

static ssize_t direction_index_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "forward reverse\n");
}
static DEVICE_ATTR_RO(direction_index);

static ssize_t zone_show(struct device *dev, struct device_attribute *attr,
			 char *buf)
{
	return sysfs_emit(buf, "joystick_rings\n");
}
static DEVICE_ATTR_RO(zone);

/* Make the current effect the MCU's power-on default. */
static ssize_t apply_store(struct device *dev, struct device_attribute *attr,
			   const char *buf, size_t count)
{
	struct ally_rgb *rgb = ally_rgb_from_rings(dev);
	const u8 apply[] = { ALLY_REPORT_ID, AURA_CMD_APPLY };
	bool val;
	int ret;

	ret = kstrtobool(buf, &val);
	if (ret)
		return ret;
	if (!val)
		return -EINVAL;

	/* Must not land between an effect's two reports. */
	guard(mutex)(&rgb->io_lock);

	ret = ally_set_feature(rgb->hdev, apply, sizeof(apply));

	return ret ?: count;
}
static DEVICE_ATTR_WO(apply);

static struct attribute *ally_rings_attrs[] = {
	&dev_attr_effect.attr,
	&dev_attr_effect_index.attr,
	&dev_attr_speed.attr,
	&dev_attr_speed_range.attr,
	&dev_attr_enabled.attr,
	&dev_attr_enabled_index.attr,
	&dev_attr_direction.attr,
	&dev_attr_direction_index.attr,
	&dev_attr_zone.attr,
	&dev_attr_apply.attr,
	NULL,
};

static const struct attribute_group ally_rings_group = {
	.attrs = ally_rings_attrs,
};

static int ally_register_rings(struct ally_rgb *rgb)
{
	static const unsigned int colors[] = {
		LED_COLOR_ID_RED, LED_COLOR_ID_GREEN, LED_COLOR_ID_BLUE,
	};
	struct led_classdev *cdev = &rgb->rings.led_cdev;
	int i, ret;

	for (i = 0; i < ARRAY_SIZE(rgb->subleds); i++) {
		rgb->subleds[i].color_index = colors[i];
		rgb->subleds[i].channel = i;
		rgb->subleds[i].intensity = ally_state.intensity[i];
	}
	rgb->rings.subled_info = rgb->subleds;
	rgb->rings.num_colors = ARRAY_SIZE(rgb->subleds);

	/*
	 * NOT FOR UPSTREAM: this is the Legion Go S's LED name. Steam looks for
	 * a short list of names, and the Ally's own is not on it.
	 */
	cdev->name = "go_s:rgb:joystick_rings";
	cdev->color = LED_COLOR_ID_RGB;
	cdev->brightness = ally_state.brightness;
	cdev->max_brightness = 100;
	cdev->brightness_set = ally_rings_brightness_set;

	led_mc_calc_color_components(&rgb->rings, cdev->brightness);

	ret = led_classdev_multicolor_register(&rgb->hdev->dev, &rgb->rings);
	if (ret)
		return ret;

	/* The multicolor class claims cdev->groups, so these go in afterwards. */
	ret = sysfs_create_group(&cdev->dev->kobj, &ally_rings_group);
	if (ret) {
		scoped_guard(spinlock_irqsave, &ally_state_lock)
			rgb->removed = true;
		led_classdev_multicolor_unregister(&rgb->rings);
		return ret;
	}

	/* SteamOS's udev rule makes them user-writable; have it run again. */
	kobject_uevent(&cdev->dev->kobj, KOBJ_CHANGE);

	return 0;
}

/* ---- Xbox button LED device --------------------------------------------- */

static struct ally_rgb *ally_rgb_from_logo(struct device *dev)
{
	return container_of_const(dev_get_drvdata(dev), struct ally_rgb, logo);
}

static int ally_logo_brightness_set(struct led_classdev *cdev,
				    enum led_brightness brightness)
{
	struct ally_rgb *rgb = container_of(cdev, struct ally_rgb, logo);
	u8 level = min_t(unsigned int, brightness, ALLY_LOGO_MAX_LEVEL);

	guard(mutex)(&rgb->io_lock);

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		if (rgb->removed)
			return 0;
		ally_state.logo_level = level;
	}

	return ally_send_logo_level(rgb, level);
}

struct ally_logo_option {
	const char *name;
	const char *alias;
	u8 wire;
};

static const struct ally_logo_option ally_logo_effects[] = {
	{ "static",	"0",		0x00 },
	{ "breathing",	"breathe",	0x01 },
	{ "strobing",	"strobe",	0x0a },
};

static const struct ally_logo_option ally_logo_speeds[] = {
	{ "slow",	"13",		0x0d },
	{ "normal",	"8",		0x08 },
	{ "fast",	"4",		0x04 },
};

static ssize_t ally_logo_option_show(const struct ally_logo_option *options,
				     size_t n, u8 wire, char *buf)
{
	size_t i;

	for (i = 0; i < n; i++)
		if (options[i].wire == wire)
			return sysfs_emit(buf, "%s\n", options[i].name);

	return -EINVAL;
}

static ssize_t ally_logo_option_store(struct device *dev,
				      const struct ally_logo_option *options,
				      size_t n, u8 *field,
				      const char *buf, size_t count)
{
	struct ally_rgb *rgb = ally_rgb_from_logo(dev);
	u8 effect, speed;
	size_t i;
	int ret;

	for (i = 0; i < n; i++)
		if (sysfs_streq(buf, options[i].name) ||
		    sysfs_streq(buf, options[i].alias))
			break;
	if (i == n)
		return -EINVAL;

	guard(mutex)(&rgb->io_lock);

	scoped_guard(spinlock_irqsave, &ally_state_lock) {
		*field = options[i].wire;
		effect = ally_state.logo_effect;
		speed = ally_state.logo_speed;
	}

	ret = ally_send_logo_effect(rgb, effect, speed);

	return ret ?: count;
}

static ssize_t logo_effect_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	return ally_logo_option_show(ally_logo_effects,
				     ARRAY_SIZE(ally_logo_effects),
				     READ_ONCE(ally_state.logo_effect), buf);
}

static ssize_t logo_effect_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	return ally_logo_option_store(dev, ally_logo_effects,
				      ARRAY_SIZE(ally_logo_effects),
				      &ally_state.logo_effect, buf, count);
}
static struct device_attribute dev_attr_logo_effect =
	__ATTR(effect, 0644, logo_effect_show, logo_effect_store);

static ssize_t logo_speed_show(struct device *dev,
			       struct device_attribute *attr, char *buf)
{
	return ally_logo_option_show(ally_logo_speeds,
				     ARRAY_SIZE(ally_logo_speeds),
				     READ_ONCE(ally_state.logo_speed), buf);
}

static ssize_t logo_speed_store(struct device *dev,
				struct device_attribute *attr,
				const char *buf, size_t count)
{
	return ally_logo_option_store(dev, ally_logo_speeds,
				      ARRAY_SIZE(ally_logo_speeds),
				      &ally_state.logo_speed, buf, count);
}
static struct device_attribute dev_attr_logo_speed =
	__ATTR(speed, 0644, logo_speed_show, logo_speed_store);

static ssize_t available_effects_show(struct device *dev,
				      struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "static breathing strobing\n");
}
static DEVICE_ATTR_RO(available_effects);

static ssize_t available_speeds_show(struct device *dev,
				     struct device_attribute *attr, char *buf)
{
	return sysfs_emit(buf, "slow normal fast\n");
}
static DEVICE_ATTR_RO(available_speeds);

static struct attribute *ally_logo_attrs[] = {
	&dev_attr_logo_effect.attr,
	&dev_attr_available_effects.attr,
	&dev_attr_logo_speed.attr,
	&dev_attr_available_speeds.attr,
	NULL,
};
ATTRIBUTE_GROUPS(ally_logo);

static int ally_register_logo(struct ally_rgb *rgb)
{
	struct led_classdev *cdev = &rgb->logo;

	cdev->name = "ally:white:xbox_logo";
	cdev->color = LED_COLOR_ID_WHITE;
	cdev->brightness = ally_state.logo_level;
	cdev->max_brightness = ALLY_LOGO_MAX_LEVEL;
	cdev->brightness_set_blocking = ally_logo_brightness_set;
	cdev->groups = ally_logo_groups;

	return led_classdev_register(&rgb->hdev->dev, cdev);
}

/* ---- attach and detach -------------------------------------------------- */

/* Is @dev the controller's configuration interface, bound to the stock driver? */
static bool ally_rgb_match(struct device *dev)
{
	struct hid_device *hdev = to_hid_device(dev);
	struct usb_interface *intf;

	/* By module: the full hid-asus from this repository has its own LEDs. */
	if (!dev->driver || !dev->driver->owner ||
	    strcmp(module_name(dev->driver->owner), ALLY_STOCK_MODULE))
		return false;

	if (!hid_is_usb(hdev) || hdev->vendor != ALLY_VENDOR_ID ||
	    (hdev->product != ALLY_PRODUCT_ID &&
	     hdev->product != ALLY_X_PRODUCT_ID))
		return false;

	intf = to_usb_interface(hdev->dev.parent);

	return intf->cur_altsetting->desc.bInterfaceNumber == ALLY_CFG_INTERFACE;
}

/* Caller holds the device lock and ally_attach_lock. */
static void ally_rgb_attach(struct hid_device *hdev)
{
	struct ally_rgb *rgb;
	int ret;

	if (ally_rgb || ally_exiting)
		return;

	rgb = kzalloc(sizeof(*rgb), GFP_KERNEL);
	if (!rgb)
		return;

	rgb->hdev = hdev;
	rgb->last_level = AURA_LEVEL_UNKNOWN;
	mutex_init(&rgb->io_lock);
	INIT_DELAYED_WORK(&rgb->work, ally_rgb_work_fn);

	ret = ally_register_rings(rgb);
	if (ret) {
		hid_err(hdev, "cannot register the joystick ring LED: %d\n", ret);
		cancel_delayed_work_sync(&rgb->work);
		mutex_destroy(&rgb->io_lock);
		kfree(rgb);
		return;
	}

	if (ally_is_xbox_board()) {
		ret = ally_register_logo(rgb);
		if (ret)
			hid_warn(hdev, "cannot register the Xbox button LED: %d\n", ret);
		else
			rgb->has_logo = true;
	}

	get_device(&hdev->dev);
	ally_rgb = rgb;
	ally_queue_resync(rgb, true, ALLY_BIND_DELAY_MS);
	hid_info(hdev, "joystick ring LED controls attached\n");
}

/* Caller holds the device lock and ally_attach_lock. */
static void ally_rgb_detach(void)
{
	struct ally_rgb *rgb = ally_rgb;

	scoped_guard(spinlock_irqsave, &ally_state_lock)
		rgb->removed = true;
	cancel_delayed_work_sync(&rgb->work);

	if (rgb->has_logo)
		led_classdev_unregister(&rgb->logo);
	sysfs_remove_group(&rgb->rings.led_cdev.dev->kobj, &ally_rings_group);
	led_classdev_multicolor_unregister(&rgb->rings);

	ally_rgb = NULL;
	put_device(&rgb->hdev->dev);
	mutex_destroy(&rgb->io_lock);
	kfree(rgb);
}

static int ally_rgb_bus_notify(struct notifier_block *nb, unsigned long action,
			       void *data)
{
	struct device *dev = data;

	switch (action) {
	case BUS_NOTIFY_BOUND_DRIVER:
		if (!ally_rgb_match(dev))
			break;
		scoped_guard(mutex, &ally_attach_lock)
			ally_rgb_attach(to_hid_device(dev));
		break;
	case BUS_NOTIFY_UNBIND_DRIVER:
		scoped_guard(mutex, &ally_attach_lock) {
			if (ally_rgb && &ally_rgb->hdev->dev == dev)
				ally_rgb_detach();
		}
		break;
	}

	return NOTIFY_DONE;
}

static struct notifier_block ally_rgb_bus_nb = {
	.notifier_call = ally_rgb_bus_notify,
};

/*
 * The stock driver blanks the rings on the way into suspend and does not bring
 * an effect back, and the MCU may have lost power. A resume that re-enumerates
 * the controller goes through unbind and bind instead.
 */
static int ally_rgb_pm_notify(struct notifier_block *nb, unsigned long action,
			      void *data)
{
	switch (action) {
	case PM_POST_SUSPEND:
	case PM_POST_HIBERNATION:
	case PM_POST_RESTORE:
		scoped_guard(mutex, &ally_attach_lock) {
			if (ally_rgb)
				ally_queue_resync(ally_rgb, false,
						  ALLY_RESUME_DELAY_MS);
		}
		break;
	}

	return NOTIFY_DONE;
}

static struct notifier_block ally_rgb_pm_nb = {
	.notifier_call = ally_rgb_pm_notify,
};

static int ally_rgb_attach_existing(struct device *dev, void *data)
{
	guard(device)(dev);

	if (ally_rgb_match(dev)) {
		guard(mutex)(&ally_attach_lock);
		ally_rgb_attach(to_hid_device(dev));
	}

	return 0;
}

static int __init ally_rgb_init(void)
{
	int ret;

	ret = bus_register_notifier(&hid_bus_type, &ally_rgb_bus_nb);
	if (ret)
		return ret;

	ret = register_pm_notifier(&ally_rgb_pm_nb);
	if (ret) {
		bus_unregister_notifier(&hid_bus_type, &ally_rgb_bus_nb);
		return ret;
	}

	/* The notifier is already live; a device seen by both attaches once. */
	bus_for_each_dev(&hid_bus_type, NULL, NULL, ally_rgb_attach_existing);

	return 0;
}

static void __exit ally_rgb_exit(void)
{
	struct device *dev = NULL;

	scoped_guard(mutex, &ally_attach_lock) {
		ally_exiting = true;
		if (ally_rgb)
			dev = get_device(&ally_rgb->hdev->dev);
	}

	/* Same order as the notifier: device lock first. */
	if (dev) {
		scoped_guard(device, dev) {
			guard(mutex)(&ally_attach_lock);
			if (ally_rgb)
				ally_rgb_detach();
		}
		put_device(dev);
	}

	unregister_pm_notifier(&ally_rgb_pm_nb);
	bus_unregister_notifier(&hid_bus_type, &ally_rgb_bus_nb);
}

module_init(ally_rgb_init);
module_exit(ally_rgb_exit);

/* Loads with the controller, next to the stock driver. */
static const struct hid_device_id ally_rgb_devices[] __maybe_unused = {
	{ HID_USB_DEVICE(ALLY_VENDOR_ID, ALLY_PRODUCT_ID) },
	{ HID_USB_DEVICE(ALLY_VENDOR_ID, ALLY_X_PRODUCT_ID) },
	{ }
};
MODULE_DEVICE_TABLE(hid, ally_rgb_devices);

MODULE_AUTHOR("ally_module contributors");
MODULE_DESCRIPTION("ROG Ally LED effects beside the stock hid-asus-ally driver");
MODULE_LICENSE("GPL");
