// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Motion sensor of the ROG Xbox Ally X20 (board RC74XA).
 *
 * Some units carry a TDK InvenSense ICM-42607 at ACPI device ICM42607 instead
 * of the Bosch BMI323 other Allys have, and no SteamOS kernel driver claims
 * it, so those units have no gyro. This driver presents the sensor the way the
 * BMI323 driver presents its own: one IIO device with accelerometer, gyroscope
 * and timestamp, sampled by whatever trigger userspace attaches. InputPlumber's
 * stock profile for the board then uses it as is.
 *
 * Register layout and timings are from the mainline inv_icm42607 driver,
 * Copyright (C) 2026 InvenSense, Inc. That driver cannot be used directly: it
 * has no ACPI match and exposes two FIFO devices InputPlumber cannot read.
 */

#include <linux/acpi.h>
#include <linux/bitfield.h>
#include <linux/cleanup.h>
#include <linux/delay.h>
#include <linux/dmi.h>
#include <linux/i2c.h>
#include <linux/iio/buffer.h>
#include <linux/iio/iio.h>
#include <linux/iio/trigger_consumer.h>
#include <linux/iio/triggered_buffer.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/mutex.h>
#include <linux/regmap.h>
#include <linux/spinlock.h>
#include <linux/string.h>

#define ICM_REG_SIGNAL_PATH_RESET	0x02
#define   ICM_SOFT_RESET		BIT(4)
#define ICM_REG_DRIVE_CONFIG2		0x04
#define   ICM_DRIVE_I2C_SLEW		GENMASK(5, 3)
#define   ICM_SLEW_12_36NS		1
#define ICM_REG_ACCEL_DATA_X1		0x0b	/* 3 accel then 3 gyro words */
#define ICM_REG_PWR_MGMT0		0x1f
#define   ICM_PWR_GYRO_MODE		GENMASK(3, 2)
#define   ICM_PWR_ACCEL_MODE		GENMASK(1, 0)
#define   ICM_MODE_LOW_NOISE		3
#define ICM_REG_GYRO_CONFIG0		0x20
#define ICM_REG_ACCEL_CONFIG0		0x21
#define   ICM_CONFIG0_FS		GENMASK(6, 5)
#define   ICM_CONFIG0_ODR		GENMASK(3, 0)
#define   ICM_GYRO_FS_2000DPS		0
#define   ICM_ACCEL_FS_4G		2
#define ICM_REG_GYRO_CONFIG1		0x23
#define ICM_REG_ACCEL_CONFIG1		0x24
#define   ICM_CONFIG1_FILTER		GENMASK(2, 0)
#define ICM_REG_INTF_CONFIG0		0x35
#define   ICM_DATA_BIG_ENDIAN		BIT(4)
#define   ICM_SIFS_CFG			GENMASK(1, 0)
#define   ICM_SIFS_SPI_DISABLE		2
#define ICM_REG_INTF_CONFIG1		0x36
#define   ICM_I3C_SDR_EN		BIT(3)
#define   ICM_I3C_DDR_EN		BIT(2)
#define   ICM_CLKSEL			GENMASK(1, 0)
#define   ICM_CLKSEL_PLL		1
#define ICM_REG_INT_STATUS		0x3a
#define   ICM_RESET_DONE		BIT(4)
#define ICM_REG_WHOAMI			0x75
#define   ICM_WHOAMI_42607		0x67
#define   ICM_WHOAMI_42607P		0x60

#define ICM_NUM_AXES			6
/* What a data register holds until the sensor has produced a sample */
#define ICM_DATA_INVALID		S16_MIN

/* The gyro must stay on for 45 ms, which also covers its 30 ms startup. */
#define ICM_GYRO_MIN_ON_MS		45

/* Output data rates, each with a low-pass filter below its Nyquist limit */
static const struct {
	int hz;
	u8 odr;
	u8 filter;
} icm_rates[] = {
	{  25, 11, 7 },		/*  16 Hz, the narrowest there is */
	{  50, 10, 7 },		/*  16 Hz */
	{ 100,  9, 5 },		/*  34 Hz */
	{ 200,  8, 3 },		/*  73 Hz */
	{ 400,  7, 1 },		/* 180 Hz */
};

static const int icm_rates_avail[] = { 25, 50, 100, 200, 400 };

#define ICM_DEFAULT_RATE		3

struct ally_imu {
	struct regmap *map;
	struct mutex lock;	/* power state, rate and @raw */
	bool powered;
	unsigned int rate;	/* index into icm_rates */
	__be16 raw[ICM_NUM_AXES];
	struct {
		s16 chan[ICM_NUM_AXES];
		aligned_s64 timestamp;
	} scan;
};

/* ---- axis order --------------------------------------------------------- */

struct ally_axes {
	u8 src[3];
	bool neg[3];
};

/*
 * The stock InputPlumber profile for this board applies x = -x, y = z, z = -y,
 * which mirrors one axis compared to the profiles of its sister boards. A
 * profile's matrix always overrides the one a driver reports, so the order
 * below mirrors that axis back. It combines the profile with the mounting
 * given in the ACPI tables for this sensor (ROMG).
 */
static struct ally_axes ally_axes = { .src = { 1, 0, 2 } };
static DEFINE_SPINLOCK(ally_axes_lock);

static int ally_axes_set(const char *val, const struct kernel_param *kp)
{
	struct ally_axes axes = {};
	unsigned int i, seen = 0;

	for (i = 0; i < 3; i++) {
		if (i && *val++ != ',')
			return -EINVAL;
		if (*val == '-' || *val == '+')
			axes.neg[i] = *val++ == '-';
		if (*val < 'x' || *val > 'z')
			return -EINVAL;
		axes.src[i] = *val++ - 'x';
		seen |= BIT(axes.src[i]);
	}
	if (seen != GENMASK(2, 0) || (*val && !sysfs_streq(val, "")))
		return -EINVAL;

	guard(spinlock)(&ally_axes_lock);
	ally_axes = axes;

	return 0;
}

static int ally_axes_get(char *buf, const struct kernel_param *kp)
{
	struct ally_axes axes;

	scoped_guard(spinlock, &ally_axes_lock)
		axes = ally_axes;

	return sysfs_emit(buf, "%s%c,%s%c,%s%c\n",
			  axes.neg[0] ? "-" : "", 'x' + axes.src[0],
			  axes.neg[1] ? "-" : "", 'x' + axes.src[1],
			  axes.neg[2] ? "-" : "", 'x' + axes.src[2]);
}

static const struct kernel_param_ops ally_axes_ops = {
	.set = ally_axes_set,
	.get = ally_axes_get,
};
module_param_cb(axes, &ally_axes_ops, NULL, 0644);
MODULE_PARM_DESC(axes,
		 "Sensor axes reported as x,y,z, each with an optional minus sign (default y,x,z)");

/* ---- sensor ------------------------------------------------------------- */

static int ally_imu_write_rate(struct ally_imu *imu)
{
	u8 odr = FIELD_PREP(ICM_CONFIG0_ODR, icm_rates[imu->rate].odr);
	u8 filter = FIELD_PREP(ICM_CONFIG1_FILTER, icm_rates[imu->rate].filter);
	int ret;

	ret = regmap_write(imu->map, ICM_REG_GYRO_CONFIG0,
			   FIELD_PREP(ICM_CONFIG0_FS, ICM_GYRO_FS_2000DPS) | odr);
	if (ret)
		return ret;

	ret = regmap_write(imu->map, ICM_REG_ACCEL_CONFIG0,
			   FIELD_PREP(ICM_CONFIG0_FS, ICM_ACCEL_FS_4G) | odr);
	if (ret)
		return ret;

	ret = regmap_update_bits(imu->map, ICM_REG_GYRO_CONFIG1,
				 ICM_CONFIG1_FILTER, filter);
	if (ret)
		return ret;

	return regmap_update_bits(imu->map, ICM_REG_ACCEL_CONFIG1,
				  ICM_CONFIG1_FILTER, filter);
}

/* Reset the chip and configure it, with both sensors left off. */
static int ally_imu_setup(struct ally_imu *imu)
{
	unsigned int val;
	int ret;

	lockdep_assert_held(&imu->lock);

	ret = regmap_write(imu->map, ICM_REG_SIGNAL_PATH_RESET, ICM_SOFT_RESET);
	if (ret)
		return ret;

	imu->powered = false;
	fsleep(1000);

	ret = regmap_read_poll_timeout(imu->map, ICM_REG_INT_STATUS, val,
				       val & ICM_RESET_DONE, 1000, 10000);
	if (ret)
		return ret;

	ret = regmap_update_bits(imu->map, ICM_REG_INTF_CONFIG1,
				 ICM_I3C_SDR_EN | ICM_I3C_DDR_EN | ICM_CLKSEL,
				 FIELD_PREP(ICM_CLKSEL, ICM_CLKSEL_PLL));
	if (ret)
		return ret;

	ret = regmap_update_bits(imu->map, ICM_REG_DRIVE_CONFIG2,
				 ICM_DRIVE_I2C_SLEW,
				 FIELD_PREP(ICM_DRIVE_I2C_SLEW, ICM_SLEW_12_36NS));
	if (ret)
		return ret;

	ret = regmap_update_bits(imu->map, ICM_REG_INTF_CONFIG0,
				 ICM_DATA_BIG_ENDIAN | ICM_SIFS_CFG,
				 ICM_DATA_BIG_ENDIAN |
				 FIELD_PREP(ICM_SIFS_CFG, ICM_SIFS_SPI_DISABLE));
	if (ret)
		return ret;

	return ally_imu_write_rate(imu);
}

static int ally_imu_set_power(struct ally_imu *imu, bool on)
{
	u8 mode = on ? ICM_MODE_LOW_NOISE : 0;
	int ret;

	lockdep_assert_held(&imu->lock);

	if (imu->powered == on)
		return 0;

	ret = regmap_write(imu->map, ICM_REG_PWR_MGMT0,
			   FIELD_PREP(ICM_PWR_GYRO_MODE, mode) |
			   FIELD_PREP(ICM_PWR_ACCEL_MODE, mode));
	if (ret)
		return ret;

	imu->powered = on;
	/* Startup plus one period, so that a sample is there to be read. */
	if (on)
		msleep(ICM_GYRO_MIN_ON_MS + 1000 / icm_rates[imu->rate].hz);

	return 0;
}

/* Read one sample and bring it into the reported axis order. */
static int ally_imu_read_sample(struct ally_imu *imu, s16 *out)
{
	struct ally_axes axes;
	s16 sample[ICM_NUM_AXES];
	int i, ret;

	lockdep_assert_held(&imu->lock);

	ret = regmap_bulk_read(imu->map, ICM_REG_ACCEL_DATA_X1, imu->raw,
			       sizeof(imu->raw));
	if (ret)
		return ret;

	for (i = 0; i < ICM_NUM_AXES; i++) {
		sample[i] = be16_to_cpu(imu->raw[i]);
		if (sample[i] == ICM_DATA_INVALID)
			return -ENODATA;
	}

	scoped_guard(spinlock, &ally_axes_lock)
		axes = ally_axes;

	for (i = 0; i < ICM_NUM_AXES; i++) {
		s16 val = sample[i / 3 * 3 + axes.src[i % 3]];

		out[i] = axes.neg[i % 3] ? -val : val;
	}

	return 0;
}

/* ---- IIO device --------------------------------------------------------- */

/* Takes the reported axes to the IIO device frame: the mirrored x, undone. */
static const struct iio_mount_matrix ally_imu_mount_matrix = {
	.rotation = {
		"-1", "0", "0",
		"0", "1", "0",
		"0", "0", "1",
	},
};

static const struct iio_mount_matrix *
ally_imu_get_mount_matrix(const struct iio_dev *indio_dev,
			  const struct iio_chan_spec *chan)
{
	return &ally_imu_mount_matrix;
}

static const struct iio_chan_spec_ext_info ally_imu_ext_info[] = {
	IIO_MOUNT_MATRIX(IIO_SHARED_BY_ALL, ally_imu_get_mount_matrix),
	{ }
};

#define ALLY_IMU_CHANNEL(_type, _axis, _index) {			\
	.type = _type,							\
	.modified = 1,							\
	.channel2 = IIO_MOD_##_axis,					\
	.info_mask_separate = BIT(IIO_CHAN_INFO_RAW),			\
	.info_mask_shared_by_type = BIT(IIO_CHAN_INFO_SCALE) |		\
				    BIT(IIO_CHAN_INFO_SAMP_FREQ),	\
	.info_mask_shared_by_type_available =				\
				    BIT(IIO_CHAN_INFO_SAMP_FREQ),	\
	.scan_index = _index,						\
	.scan_type = {							\
		.sign = 's',						\
		.realbits = 16,						\
		.storagebits = 16,					\
		.endianness = IIO_CPU,					\
	},								\
	.ext_info = ally_imu_ext_info,					\
}

static const struct iio_chan_spec ally_imu_channels[] = {
	ALLY_IMU_CHANNEL(IIO_ACCEL, X, 0),
	ALLY_IMU_CHANNEL(IIO_ACCEL, Y, 1),
	ALLY_IMU_CHANNEL(IIO_ACCEL, Z, 2),
	ALLY_IMU_CHANNEL(IIO_ANGL_VEL, X, 3),
	ALLY_IMU_CHANNEL(IIO_ANGL_VEL, Y, 4),
	ALLY_IMU_CHANNEL(IIO_ANGL_VEL, Z, 5),
	IIO_CHAN_SOFT_TIMESTAMP(ICM_NUM_AXES),
};

/* Always sampled whole; the IIO core picks out what was asked for. */
static const unsigned long ally_imu_scan_masks[] = {
	GENMASK(ICM_NUM_AXES - 1, 0),
	0
};

static int ally_imu_read_raw(struct iio_dev *indio_dev,
			     struct iio_chan_spec const *chan,
			     int *val, int *val2, long mask)
{
	struct ally_imu *imu = iio_priv(indio_dev);
	s16 sample[ICM_NUM_AXES];
	int ret;

	switch (mask) {
	case IIO_CHAN_INFO_RAW:
		if (!iio_device_claim_direct(indio_dev))
			return -EBUSY;
		scoped_guard(mutex, &imu->lock) {
			ret = ally_imu_set_power(imu, true);
			if (!ret)
				ret = ally_imu_read_sample(imu, sample);
			ally_imu_set_power(imu, false);
		}
		iio_device_release_direct(indio_dev);
		if (ret)
			return ret;
		*val = sample[chan->scan_index];
		return IIO_VAL_INT;

	case IIO_CHAN_INFO_SCALE:
		*val = 0;
		/* +-4 g in m/s^2 and +-2000 degrees/s in rad/s, per LSB */
		*val2 = chan->type == IIO_ACCEL ? 1197101 : 1065264;
		return IIO_VAL_INT_PLUS_NANO;

	case IIO_CHAN_INFO_SAMP_FREQ:
		*val = icm_rates[READ_ONCE(imu->rate)].hz;
		return IIO_VAL_INT;

	default:
		return -EINVAL;
	}
}

static int ally_imu_read_avail(struct iio_dev *indio_dev,
			       struct iio_chan_spec const *chan,
			       const int **vals, int *type, int *length,
			       long mask)
{
	if (mask != IIO_CHAN_INFO_SAMP_FREQ)
		return -EINVAL;

	*vals = icm_rates_avail;
	*type = IIO_VAL_INT;
	*length = ARRAY_SIZE(icm_rates_avail);

	return IIO_AVAIL_LIST;
}

/* One rate for both sensors: they are read together. */
static int ally_imu_write_raw(struct iio_dev *indio_dev,
			      struct iio_chan_spec const *chan,
			      int val, int val2, long mask)
{
	struct ally_imu *imu = iio_priv(indio_dev);
	unsigned int i, old;
	int ret;

	if (mask != IIO_CHAN_INFO_SAMP_FREQ || val2)
		return -EINVAL;

	for (i = 0; i < ARRAY_SIZE(icm_rates); i++)
		if (icm_rates[i].hz == val)
			break;
	if (i == ARRAY_SIZE(icm_rates))
		return -EINVAL;

	guard(mutex)(&imu->lock);

	old = imu->rate;
	WRITE_ONCE(imu->rate, i);
	ret = ally_imu_write_rate(imu);
	if (ret)
		WRITE_ONCE(imu->rate, old);

	return ret;
}

static const struct iio_info ally_imu_info = {
	.read_raw = ally_imu_read_raw,
	.read_avail = ally_imu_read_avail,
	.write_raw = ally_imu_write_raw,
};

static irqreturn_t ally_imu_trigger_handler(int irq, void *p)
{
	struct iio_poll_func *pf = p;
	struct iio_dev *indio_dev = pf->indio_dev;
	struct ally_imu *imu = iio_priv(indio_dev);
	int ret;

	scoped_guard(mutex, &imu->lock) {
		ret = ally_imu_read_sample(imu, imu->scan.chan);
		if (!ret)
			iio_push_to_buffers_with_ts(indio_dev, &imu->scan,
						    sizeof(imu->scan),
						    pf->timestamp);
	}
	if (ret && ret != -ENODATA)
		dev_err_ratelimited(regmap_get_device(imu->map),
				    "cannot read a sample: %d\n", ret);

	iio_trigger_notify_done(indio_dev->trig);

	return IRQ_HANDLED;
}

static int ally_imu_buffer_preenable(struct iio_dev *indio_dev)
{
	struct ally_imu *imu = iio_priv(indio_dev);

	guard(mutex)(&imu->lock);

	return ally_imu_set_power(imu, true);
}

static int ally_imu_buffer_postdisable(struct iio_dev *indio_dev)
{
	struct ally_imu *imu = iio_priv(indio_dev);

	guard(mutex)(&imu->lock);

	return ally_imu_set_power(imu, false);
}

static const struct iio_buffer_setup_ops ally_imu_buffer_ops = {
	.preenable = ally_imu_buffer_preenable,
	.postdisable = ally_imu_buffer_postdisable,
};

/* ---- driver ------------------------------------------------------------- */

static const struct regmap_config ally_imu_regmap_config = {
	.reg_bits = 8,
	.val_bits = 8,
	.max_register = ICM_REG_WHOAMI,
};

static void ally_imu_power_off(void *data)
{
	struct ally_imu *imu = data;

	guard(mutex)(&imu->lock);
	ally_imu_set_power(imu, false);
}

static int ally_imu_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct iio_dev *indio_dev;
	struct ally_imu *imu;
	unsigned int whoami;
	int ret;

	/* The axis order is only right for this board. */
	if (!dmi_match(DMI_BOARD_NAME, "RC74XA"))
		return -ENODEV;

	indio_dev = devm_iio_device_alloc(dev, sizeof(*imu));
	if (!indio_dev)
		return -ENOMEM;

	imu = iio_priv(indio_dev);
	imu->rate = ICM_DEFAULT_RATE;
	ret = devm_mutex_init(dev, &imu->lock);
	if (ret)
		return ret;

	imu->map = devm_regmap_init_i2c(client, &ally_imu_regmap_config);
	if (IS_ERR(imu->map))
		return dev_err_probe(dev, PTR_ERR(imu->map), "no register map\n");

	ret = regmap_read(imu->map, ICM_REG_WHOAMI, &whoami);
	if (ret)
		return dev_err_probe(dev, ret, "cannot read the chip ID\n");
	if (whoami != ICM_WHOAMI_42607 && whoami != ICM_WHOAMI_42607P)
		return dev_err_probe(dev, -ENODEV, "unknown chip ID %#04x\n",
				     whoami);

	scoped_guard(mutex, &imu->lock)
		ret = ally_imu_setup(imu);
	if (ret)
		return dev_err_probe(dev, ret, "cannot set up the sensor\n");

	ret = devm_add_action_or_reset(dev, ally_imu_power_off, imu);
	if (ret)
		return ret;

	/*
	 * NOT FOR UPSTREAM: the stock InputPlumber profile for this board
	 * looks for the motion sensor under the BMI323 driver's name.
	 */
	indio_dev->name = "bmi323-imu";
	indio_dev->info = &ally_imu_info;
	indio_dev->modes = INDIO_DIRECT_MODE;
	indio_dev->channels = ally_imu_channels;
	indio_dev->num_channels = ARRAY_SIZE(ally_imu_channels);
	indio_dev->available_scan_masks = ally_imu_scan_masks;
	i2c_set_clientdata(client, indio_dev);

	ret = devm_iio_triggered_buffer_setup(dev, indio_dev,
					      iio_pollfunc_store_time,
					      ally_imu_trigger_handler,
					      &ally_imu_buffer_ops);
	if (ret)
		return dev_err_probe(dev, ret, "cannot set up the buffer\n");

	ret = devm_iio_device_register(dev, indio_dev);
	if (ret)
		return dev_err_probe(dev, ret, "cannot register the IIO device\n");

	dev_info(dev, "ICM-42607 motion sensor, chip ID %#04x\n", whoami);

	return 0;
}

static int ally_imu_suspend(struct device *dev)
{
	struct iio_dev *indio_dev = dev_get_drvdata(dev);
	struct ally_imu *imu = iio_priv(indio_dev);
	int ret;

	ret = iio_device_suspend_triggering(indio_dev);
	if (ret)
		return ret;

	guard(mutex)(&imu->lock);
	ret = ally_imu_set_power(imu, false);
	if (ret)
		dev_warn(dev, "cannot turn the sensor off: %d\n", ret);

	return 0;
}

static int ally_imu_resume(struct device *dev)
{
	struct iio_dev *indio_dev = dev_get_drvdata(dev);
	struct ally_imu *imu = iio_priv(indio_dev);
	int ret;

	/* It may have lost power, so start over. */
	scoped_guard(mutex, &imu->lock) {
		ret = ally_imu_setup(imu);
		if (!ret && iio_buffer_enabled(indio_dev))
			ret = ally_imu_set_power(imu, true);
	}
	if (ret)
		dev_err(dev, "cannot restart the sensor: %d\n", ret);

	/* Undoes the suspend even so; a reader then sees errors, not a hang. */
	return iio_device_resume_triggering(indio_dev) ?: ret;
}

static DEFINE_SIMPLE_DEV_PM_OPS(ally_imu_pm_ops, ally_imu_suspend,
				ally_imu_resume);

static const struct acpi_device_id ally_imu_acpi_match[] = {
	{ "ICM42607" },
	{ }
};
MODULE_DEVICE_TABLE(acpi, ally_imu_acpi_match);

static struct i2c_driver ally_imu_driver = {
	.driver = {
		.name = "ally_imu",
		.acpi_match_table = ally_imu_acpi_match,
		.pm = pm_sleep_ptr(&ally_imu_pm_ops),
	},
	.probe = ally_imu_probe,
};
module_i2c_driver(ally_imu_driver);

MODULE_AUTHOR("ally_module contributors");
MODULE_DESCRIPTION("ICM-42607 motion sensor of the ROG Xbox Ally X20");
MODULE_LICENSE("GPL");
