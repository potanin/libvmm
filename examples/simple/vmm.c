/*
 * Copyright 2023, UNSW
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <microkit.h>
#include <libvmm/libvmm.h>

/*
 * Guest RAM size. For BOARD_orin_agx we use 768 MiB so a full distro
 * initrd (Alpine, later Debian/Ubuntu) has comfortable headroom; other
 * boards keep the original 256 MiB since they're booting busybox.
 */
#if defined(BOARD_orin_agx)
#define GUEST_RAM_SIZE 0x30000000
#else
#define GUEST_RAM_SIZE 0x10000000
#endif

#if defined(BOARD_qemu_virt_aarch64)
#define GUEST_DTB_VADDR 0x4f000000
#define GUEST_INIT_RAM_DISK_VADDR 0x4d000000
#elif defined(BOARD_odroidc4)
#define GUEST_DTB_VADDR 0x2f000000
#define GUEST_INIT_RAM_DISK_VADDR 0x2d700000
#elif defined(BOARD_maaxboard)
#define GUEST_DTB_VADDR 0x4f000000
#define GUEST_INIT_RAM_DISK_VADDR 0x4c000000
#elif defined(BOARD_orin_agx)
/* Guest RAM lives at [0xc2000000..0xd2000000); DTB + initrd must be inside it
 * or the VMM faults on the initial memcpy. Moved from 0x90000000 to test
 * whether the DFSC=0 stage-1 fault is PA-bit-pattern-dependent. */
#define GUEST_DTB_VADDR 0xd1000000
#define GUEST_INIT_RAM_DISK_VADDR 0xcf000000
#else
#error Need to define guest kernel image address and DTB address
#endif

/* For simplicity we just enforce the serial IRQ channel number to be the same
 * across platforms. */
#define SERIAL_IRQ_CH 1

#if defined(BOARD_qemu_virt_aarch64)
#define SERIAL_IRQ 33
#elif defined(BOARD_odroidc4)
#define SERIAL_IRQ 225
#elif defined(BOARD_maaxboard)
#define SERIAL_IRQ 58
#elif defined(BOARD_orin_agx)
/* UARTC SPI 114 -> GIC IRQ 32 + 114 = 146. */
#define SERIAL_IRQ 146
/* HSP / MGBE / host1x / VIC passthrough IRQs. Channels 2-14 = HSP TOP0 +
 * AON for the TCU console. Channel 15 = MGBE0 macirq (Phase 1.3 networking).
 * Channels 16-25 = host1x syncpt0-7 + host1x general + VIC (Phase 2.2
 * graphics passthrough). Must match the <irq> entries in simple.system.
 * Table is {microkit_channel, gic_irq}. */
#define NUM_HSP_IRQS 24
static const struct { int ch; int irq; } hsp_irq_map[NUM_HSP_IRQS] = {
    { 2,  208 },  /* SPI 176 HSP TOP0 doorbell */
    { 3,  152 },  /* SPI 120 HSP TOP0 shared0 */
    { 4,  153 },  /* SPI 121 HSP TOP0 shared1 */
    { 5,  154 },  /* SPI 122 HSP TOP0 shared2 */
    { 6,  155 },  /* SPI 123 HSP TOP0 shared3 */
    { 7,  156 },  /* SPI 124 HSP TOP0 shared4 */
    { 8,  157 },  /* SPI 125 HSP TOP0 shared5 */
    { 9,  158 },  /* SPI 126 HSP TOP0 shared6 */
    {10,  159 },  /* SPI 127 HSP TOP0 shared7 */
    {11,  165 },  /* SPI 133 HSP AON shared1 */
    {12,  166 },  /* SPI 134 HSP AON shared2 */
    {13,  167 },  /* SPI 135 HSP AON shared3 */
    {14,  168 },  /* SPI 136 HSP AON shared4 */
    {15,  416 },  /* SPI 384 MGBE0 macirq */
    {16,  480 },  /* SPI 448 host1x syncpt0 */
    {17,  481 },  /* SPI 449 host1x syncpt1 */
    {18,  482 },  /* SPI 450 host1x syncpt2 */
    {19,  483 },  /* SPI 451 host1x syncpt3 */
    {20,  484 },  /* SPI 452 host1x syncpt4 */
    {21,  485 },  /* SPI 453 host1x syncpt5 */
    {22,  486 },  /* SPI 454 host1x syncpt6 */
    {23,  487 },  /* SPI 455 host1x syncpt7 */
    {24,  295 },  /* SPI 263 host1x general */
    {25,  238 },  /* SPI 206 VIC */
};
#else
#error Need to define serial interrupt
#endif

/* Data for the guest's kernel image. */
extern char _guest_kernel_image[];
extern char _guest_kernel_image_end[];
/* Data for the device tree to be passed to the kernel. */
extern char _guest_dtb_image[];
extern char _guest_dtb_image_end[];
/* Data for the initial RAM disk to be passed to the kernel. */
extern char _guest_initrd_image[];
extern char _guest_initrd_image_end[];
/* Microkit will set this variable to the start of the guest RAM memory region. */
uintptr_t guest_ram_vaddr;

static void serial_ack(size_t vcpu_id, int irq, void *cookie)
{
    /*
     * For now we by default simply ack the serial IRQ, we have not
     * come across a case yet where more than this needs to be done.
     */
    microkit_irq_ack(SERIAL_IRQ_CH);
}

void init(void)
{
    /* Initialise the VMM, the VCPU(s), and start the guest */
    LOG_VMM("starting \"%s\"\n", microkit_name);
    /* Place all the binaries in the right locations before starting the guest */
    size_t kernel_size = _guest_kernel_image_end - _guest_kernel_image;
    size_t dtb_size = _guest_dtb_image_end - _guest_dtb_image;
    size_t initrd_size = _guest_initrd_image_end - _guest_initrd_image;
    uintptr_t kernel_pc = linux_setup_images(guest_ram_vaddr, (uintptr_t)_guest_kernel_image, kernel_size,
                                             (uintptr_t)_guest_dtb_image, GUEST_DTB_VADDR, dtb_size,
                                             (uintptr_t)_guest_initrd_image, GUEST_INIT_RAM_DISK_VADDR, initrd_size);
    if (!kernel_pc) {
        LOG_VMM_ERR("Failed to initialise guest images\n");
        return;
    }
    /* Initialise the virtual GIC driver */
    bool success = virq_controller_init();
    if (!success) {
        LOG_VMM_ERR("Failed to initialise emulated interrupt controller\n");
        return;
    }
    success = virq_register(GUEST_BOOT_VCPU_ID, SERIAL_IRQ, &serial_ack, NULL);
    /* Just in case there is already an interrupt available to handle, we ack it here. */
    microkit_irq_ack(SERIAL_IRQ_CH);
#if defined(BOARD_orin_agx)
    /* Register passthrough for each HSP IRQ so Linux's tegra-hsp-mbox and
     * tegra-tcu drivers can see doorbell + shared-mailbox interrupts and
     * handle TCU input/output. */
    for (int i = 0; i < NUM_HSP_IRQS; i++) {
        virq_register_passthrough(GUEST_BOOT_VCPU_ID, hsp_irq_map[i].irq, hsp_irq_map[i].ch);
    }
#endif
    /* Finally start the guest */
    guest_start(kernel_pc, GUEST_DTB_VADDR, GUEST_INIT_RAM_DISK_VADDR);
}

void notified(microkit_channel ch)
{
    switch (ch) {
    case SERIAL_IRQ_CH: {
        bool success = virq_inject(SERIAL_IRQ);
        if (!success) {
            LOG_VMM_ERR("IRQ %d dropped\n", SERIAL_IRQ);
        }
        break;
    }
    default:
#if defined(BOARD_orin_agx)
        /* HSP passthrough IRQs — forward to guest without per-channel
         * switching via the libvmm passthrough map. */
        if (!virq_handle_passthrough(ch)) {
            LOG_VMM_ERR("passthrough IRQ ch=0x%lx handling failed\n", ch);
        }
#else
        printf("Unexpected channel, ch: 0x%lx\n", ch);
#endif
        break;
    }
}

/*
 * The primary purpose of the VMM after initialisation is to act as a fault-handler.
 * Whenever our guest causes an exception, it gets delivered to this entry point for
 * the VMM to handle.
 */
seL4_Bool fault(microkit_child child, microkit_msginfo msginfo, microkit_msginfo *reply_msginfo)
{
    bool success = fault_handle(child, msginfo);
    if (success) {
        /* Now that we have handled the fault successfully, we reply to it so
         * that the guest can resume execution. */
        *reply_msginfo = microkit_msginfo_new(0, 0);
        return seL4_True;
    }

    return seL4_False;
}
