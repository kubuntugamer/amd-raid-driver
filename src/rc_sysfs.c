// SPDX-License-Identifier: GPL-2.0-only
/*
 * AMD-RAID Linux driver — sysfs entries
 *
 * Copyright (C) 2025-2026 Joey Troy and contributors.
 *
 * Exposes per-adapter statistics under the standard PCI driver
 * sysfs tree.
 *
 * Original work, independently authored from clean-room reverse
 * engineering of the AMD-RAID Windows driver binaries under DMCA
 * §1201(f) interoperability protections.  See docs/RE_METHODOLOGY.md.
 */

#include "rc_linux.h"
#include <linux/hwmon.h>
#include <linux/math64.h>
#include <linux/unaligned.h>

/*----------------------------------------------------------------------
 * Adapter attributes
 *----------------------------------------------------------------------*/

static ssize_t adapter_info_show(struct device *dev,
                                  struct device_attribute *attr,
                                  char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);

    if (!adapter)
        return -ENODEV;

    return sysfs_emit(buf,
                   "Vendor: 0x%04x\n"
                   "Device: 0x%04x\n"
                   "Subsystem Vendor: 0x%04x\n"
                   "Subsystem Device: 0x%04x\n"
                   "Revision: 0x%02x\n"
                   "Instance: %d\n"
                   "IRQ Mode: %s\n"
                   "IRQ Vector: %d\n",
                   adapter->vendor_id,
                   adapter->device_id,
                   adapter->subsystem_vendor,
                   adapter->subsystem_device,
                   adapter->revision,
                   adapter->instance,
                   adapter->irq_mode == RC_IRQ_MODE_MSIX ? "MSI-X" :
                   adapter->irq_mode == RC_IRQ_MODE_MSI  ? "MSI" : "Legacy",
                   adapter->irq_vector);
}
static DEVICE_ATTR_RO(adapter_info);

static ssize_t queue_stats_show(struct device *dev,
                                 struct device_attribute *attr,
                                 char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    struct rc_hw_queue_context *hw;
    ssize_t len = 0;

    if (!adapter)
        return -ENODEV;

    hw = &adapter->hw;

    len += sysfs_emit_at(buf, len,
                   "Command Queue:\n"
                   "  Size: %u\n"
                   "  Head: %u\n"
                   "  Tail: %u\n"
                   "  DMA Address: 0x%llx\n"
                   "\n"
                   "Completion Queue:\n"
                   "  Size: %u\n"
                   "  Head: %u\n"
                   "  DMA Address: 0x%llx\n"
                   "\n"
                   "Statistics:\n"
                   "  IRQ Count: %d\n"
                   "  Command Sequence: %d\n"
                   "  Completions: %d\n"
                   "  Sync Completions: %d\n",
                   hw->cmd_queue_size,
                   hw->cmd_queue_head,
                   hw->cmd_queue_tail,
                   (unsigned long long)hw->cmd_queue_dma,
                   hw->comp_queue_size,
                   hw->comp_queue_head,
                   (unsigned long long)hw->comp_queue_dma,
                   atomic_read(&hw->irq_count),
                   atomic_read(&hw->cmd_sequence),
                   atomic_read(&hw->completion_count),
                   atomic_read(&hw->sync_completion_count));

    return len;
}
static DEVICE_ATTR_RO(queue_stats);

static ssize_t doorbell_state_show(struct device *dev,
                                    struct device_attribute *attr,
                                    char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    struct rc_doorbell_state *doorbell;

    if (!adapter)
        return -ENODEV;

    doorbell = &adapter->ctx.doorbell;

    return sysfs_emit(buf,
                   "Adapter Active: %s\n"
                   "Fast Path Enabled: %s\n"
                   "Queue State: 0x%02x\n"
                   "Queue Mode: 0x%02x\n"
                   "Variants: 0x%04x 0x%04x 0x%04x 0x%04x\n",
                   doorbell->adapter_active ? "yes" : "no",
                   doorbell->fast_path_enabled ? "yes" : "no",
                   doorbell->queue_state,
                   doorbell->queue_mode,
                   doorbell->variant[0],
                   doorbell->variant[1],
                   doorbell->variant[2],
                   doorbell->variant[3]);
}
static DEVICE_ATTR_RO(doorbell_state);

static ssize_t bar_mapping_show(struct device *dev,
                                 struct device_attribute *attr,
                                 char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    struct rc_dev_context *ctx;
    ssize_t len = 0;
    u32 i;

    if (!adapter)
        return -ENODEV;

    ctx = &adapter->ctx;

    len += sysfs_emit_at(buf, len, "Primary MMIO:\n");
    len += sysfs_emit_at(buf, len, "  Physical: 0x%llx\n",
                   (unsigned long long)ctx->mmio_phys);
    len += sysfs_emit_at(buf, len, "  Length: 0x%llx\n",
                   (unsigned long long)ctx->mmio_len);
    len += sysfs_emit_at(buf, len, "  Virtual: %p\n\n", ctx->mmio_base);

    len += sysfs_emit_at(buf, len, "BAR Mappings:\n");
    for (i = 0; i < RC_MAX_BARS; i++) {
        if (!ctx->bar[i].len)
            continue;

        len += sysfs_emit_at(buf, len,
                       "  BAR%u: phys=0x%llx len=0x%llx flags=0x%x virt=%p\n",
                       i,
                       (unsigned long long)ctx->bar[i].phys,
                       (unsigned long long)ctx->bar[i].len,
                       ctx->bar[i].flags,
                       ctx->bar[i].virt);
    }

    return len;
}
static DEVICE_ATTR_RO(bar_mapping);

static ssize_t reset_store(struct device *dev,
                            struct device_attribute *attr,
                            const char *buf, size_t count)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    int ret;

    if (!adapter)
        return -ENODEV;

    /* -EOPNOTSUPP, not the kernel-internal -ENOTSUPP, which must never
     * leak to userspace. */
    if (adapter->ctx.ctrl_mode != RC_CTRL_MODE_NVME)
        return -EOPNOTSUPP;

    /* Accept "1" or "1\n" only — avoid acting on stray writes. */
    if (!((count == 1 && buf[0] == '1') ||
          (count == 2 && buf[0] == '1' && buf[1] == '\n')))
        return -EINVAL;

    ret = rc_nvme_reset_controller(adapter);
    return ret < 0 ? ret : (ssize_t)count;
}
static DEVICE_ATTR_WO(reset);

static ssize_t pending_requests_show(struct device *dev,
                                      struct device_attribute *attr,
                                      char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    struct rc_hw_queue_context *hw;
    unsigned long flags;
    u32 count = 0;
    u32 i;

    if (!adapter)
        return -ENODEV;

    hw = &adapter->hw;

    // Count pending requests under the same lock the writers use.
    spin_lock_irqsave(&hw->pending_lock, flags);
    for (i = 0; i < RC_MAX_PENDING_REQUESTS; i++) {
        if (hw->pending_reqs[i].rq)
            count++;
    }
    spin_unlock_irqrestore(&hw->pending_lock, flags);

    return sysfs_emit(buf, "Pending Requests: %u / %u\n",
                      count, RC_MAX_PENDING_REQUESTS);
}
static DEVICE_ATTR_RO(pending_requests);

static ssize_t temp_show(struct device *dev,
                          struct device_attribute *attr,
                          char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    int millidegc;
    int ret;

    if (!adapter)
        return -ENODEV;

    ret = rc_nvme_read_composite_temp(adapter, &millidegc);
    if (ret)
        return ret;

    return sysfs_emit(buf, "%d\n", millidegc);
}
static DEVICE_ATTR_RO(temp);

struct rc_smart_u128 {
    u32 w[4];	/* little-endian limbs: w[0] is least significant */
};

static void rc_smart_u128_load(struct rc_smart_u128 *v, const u8 *p)
{
    v->w[0] = get_unaligned_le32(p);
    v->w[1] = get_unaligned_le32(p + 4);
    v->w[2] = get_unaligned_le32(p + 8);
    v->w[3] = get_unaligned_le32(p + 12);
}

static bool rc_smart_u128_is_zero(const struct rc_smart_u128 *v)
{
    return !(v->w[0] | v->w[1] | v->w[2] | v->w[3]);
}

/* Divide v by a small positive divisor in place, returning the remainder. */
static u64 rc_smart_u128_div_small(struct rc_smart_u128 *v, u32 divisor)
{
    u64 rem = 0;
    int i;

    for (i = 3; i >= 0; i--) {
        u64 cur = (rem << 32) | v->w[i];

        v->w[i] = (u32)div64_u64_rem(cur, divisor, &rem);
    }
    return rem;
}

/* Format a 128-bit value as a decimal string (always NUL-terminated). */
static void rc_smart_u128_to_dec(const struct rc_smart_u128 *in,
                                 char *buf, size_t size)
{
    struct rc_smart_u128 v = *in;
    char tmp[40];
    int n = 0;
    size_t i;

    if (!size)
        return;
    if (rc_smart_u128_is_zero(&v)) {
        scnprintf(buf, size, "0");
        return;
    }
    while (!rc_smart_u128_is_zero(&v) && n < (int)sizeof(tmp)) {
        u64 rem = rc_smart_u128_div_small(&v, 10);

        tmp[n++] = (char)('0' + rem);
    }
    for (i = 0; i < (size_t)n && i + 1 < size; i++)
        buf[i] = tmp[n - 1 - i];
    buf[i] = '\0';
}

/* Format a 128-bit decimal counter from the SMART log. */
static void rc_smart_counter(const u8 *p, char *buf, size_t size)
{
    struct rc_smart_u128 v;

    rc_smart_u128_load(&v, p);
    rc_smart_u128_to_dec(&v, buf, size);
}

/* Format a 128-bit Data Units counter in decimal TB.  Each unit is
 * 512,000 bytes, so 1 TB (10^12 bytes) = 1,953,125 units. */
static void rc_smart_data_tb(const u8 *p, char *buf, size_t size)
{
    struct rc_smart_u128 v;
    char whole[40];
    u64 rem;
    u64 frac;

    rc_smart_u128_load(&v, p);
    rem = rc_smart_u128_div_small(&v, 1953125);
    frac = rem * 100 / 1953125;
    rc_smart_u128_to_dec(&v, whole, sizeof(whole));
    scnprintf(buf, size, "%s.%02llu TB", whole, (unsigned long long)frac);
}

static void rc_smart_temp_c(u16 kelvin, char *buf, size_t size)
{
    int centi;

    if (!kelvin) {
        scnprintf(buf, size, "N/A");
        return;
    }
    /* 0 degC = 273.15 K, so centi-degC = K * 100 - 27315. */
    centi = (int)kelvin * 100 - 27315;
    if (centi < 0)
        scnprintf(buf, size, "-%d.%02d \xc2\xb0" "C",
                  (-centi) / 100, (-centi) % 100);
    else
        scnprintf(buf, size, "%d.%02d \xc2\xb0" "C",
                  centi / 100, centi % 100);
}

static ssize_t smart_health_show(struct device *dev,
                                 struct device_attribute *attr,
                                 char *buf)
{
    struct pci_dev *pdev = to_pci_dev(dev);
    struct rc_adapter *adapter = pci_get_drvdata(pdev);
    u8 log[RC_NVME_LOG_SMART_BYTES];
    char temp[24], data_read[48], data_written[48];
    char power_cycles[40], power_hours[40], unsafe[40], media_errors[40];
    u16 kelvin;
    int ret;

    if (!adapter)
        return -ENODEV;

    ret = rc_nvme_read_smart_log(adapter, log);
    if (ret)
        return ret;

    kelvin = get_unaligned_le16(log + RC_NVME_LOG_SMART_TEMP_OFF);
    rc_smart_temp_c(kelvin, temp, sizeof(temp));
    rc_smart_data_tb(log + RC_NVME_LOG_SMART_DATA_READ_OFF,
                     data_read, sizeof(data_read));
    rc_smart_data_tb(log + RC_NVME_LOG_SMART_DATA_WRITTEN_OFF,
                     data_written, sizeof(data_written));
    rc_smart_counter(log + RC_NVME_LOG_SMART_POWER_CYCLES_OFF,
                     power_cycles, sizeof(power_cycles));
    rc_smart_counter(log + RC_NVME_LOG_SMART_POWER_ON_HOURS_OFF,
                     power_hours, sizeof(power_hours));
    rc_smart_counter(log + RC_NVME_LOG_SMART_UNSAFE_SHUTDOWNS_OFF,
                     unsafe, sizeof(unsafe));
    rc_smart_counter(log + RC_NVME_LOG_SMART_MEDIA_ERRORS_OFF,
                     media_errors, sizeof(media_errors));

    return sysfs_emit(buf,
                      "Critical Warning: 0x%02x\n"
                      "Composite Temperature: %s\n"
                      "Available Spare: %u%%\n"
                      "Available Spare Threshold: %u%%\n"
                      "Percentage Used: %u%%\n"
                      "Data Read: %s\n"
                      "Data Written: %s\n"
                      "Power Cycles: %s\n"
                      "Power-On Hours: %s\n"
                      "Unsafe Shutdowns: %s\n"
                      "Media/Data Integrity Errors: %s\n",
                      log[RC_NVME_LOG_SMART_CRIT_WARN_OFF],
                      temp,
                      log[RC_NVME_LOG_SMART_AVAIL_SPARE_OFF],
                      log[RC_NVME_LOG_SMART_AVAIL_SPARE_THRESH_OFF],
                      log[RC_NVME_LOG_SMART_PCT_USED_OFF],
                      data_read,
                      data_written,
                      power_cycles,
                      power_hours,
                      unsafe,
                      media_errors);
}
static DEVICE_ATTR_RO(smart_health);

static struct attribute *rc_adapter_attrs[] = {
    &dev_attr_adapter_info.attr,
    &dev_attr_queue_stats.attr,
    &dev_attr_doorbell_state.attr,
    &dev_attr_bar_mapping.attr,
    &dev_attr_pending_requests.attr,
    &dev_attr_temp.attr,
    &dev_attr_smart_health.attr,
    &dev_attr_reset.attr,
    NULL,
};

/*----------------------------------------------------------------------
 * Hwmon temperature sensor (temp1_input, millidegrees Celsius)
 *----------------------------------------------------------------------*/

static int rc_hwmon_read(struct device *dev, enum hwmon_sensor_types type,
                         u32 attr, int channel, long *val)
{
    struct rc_adapter *adapter = dev_get_drvdata(dev);
    int millidegc;
    int ret;

    if (type != hwmon_temp || attr != hwmon_temp_input)
        return -EOPNOTSUPP;
    if (!adapter)
        return -ENODEV;

    ret = rc_nvme_read_composite_temp(adapter, &millidegc);
    if (ret)
        return ret;

    *val = millidegc;
    return 0;
}

static const struct hwmon_ops rc_hwmon_ops = {
    .visible = 0444,
    .read = rc_hwmon_read,
};

static const struct hwmon_channel_info * const rc_hwmon_info[] = {
    HWMON_CHANNEL_INFO(temp, HWMON_T_INPUT),
    NULL
};

static const struct hwmon_chip_info rc_hwmon_chip_info = {
    .ops = &rc_hwmon_ops,
    .info = rc_hwmon_info,
};

static const struct attribute_group rc_adapter_attr_group = {
    .name = "rcraid",
    .attrs = rc_adapter_attrs,
};

/*----------------------------------------------------------------------
 * Sysfs initialization & cleanup
 *----------------------------------------------------------------------*/

int rc_sysfs_create(struct rc_adapter *adapter)
{
    int ret;

    ret = sysfs_create_group(&adapter->pdev->dev.kobj,
                             &rc_adapter_attr_group);
    if (ret) {
        rc_printk(RC_ERROR, "rc_sysfs_create: failed to create sysfs group\n");
        return ret;
    }

    if (adapter->ctx.ctrl_mode == RC_CTRL_MODE_NVME) {
        adapter->hwmon_dev =
            hwmon_device_register_with_info(&adapter->pdev->dev, "rcraid",
                                            adapter, &rc_hwmon_chip_info,
                                            NULL);
        if (IS_ERR(adapter->hwmon_dev)) {
            ret = PTR_ERR(adapter->hwmon_dev);
            adapter->hwmon_dev = NULL;
            rc_printk(RC_WARN,
                      "rc_sysfs_create: hwmon registration failed (%d) for adapter %d\n",
                      ret, adapter->instance);
        } else {
            rc_printk(RC_INFO,
                      "rc_sysfs_create: registered hwmon temp sensor for adapter %d\n",
                      adapter->instance);
        }
    }

    rc_printk(RC_INFO, "rc_sysfs_create: created sysfs entries for adapter %d\n",
              adapter->instance);

    return 0;
}

void rc_sysfs_remove(struct rc_adapter *adapter)
{
    if (adapter->hwmon_dev) {
        hwmon_device_unregister(adapter->hwmon_dev);
        adapter->hwmon_dev = NULL;
    }
    sysfs_remove_group(&adapter->pdev->dev.kobj, &rc_adapter_attr_group);
    rc_printk(RC_INFO, "rc_sysfs_remove: removed sysfs entries for adapter %d\n",
              adapter->instance);
}
