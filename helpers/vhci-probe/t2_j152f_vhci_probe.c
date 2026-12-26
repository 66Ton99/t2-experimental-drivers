// SPDX-License-Identifier: GPL-2.0-only
#include <linux/kprobes.h>
#include <linux/module.h>
#include <linux/ptrace.h>
#include <linux/ratelimit.h>
#include <linux/usb.h>

#include "transfer.h"

struct probe_record {
	u8 endpoint;
	u8 device;
	u32 length;
	u32 actual_length;
	int status;
};

static DEFINE_RATELIMIT_STATE(t2_probe_limit, HZ, 20);

static int enqueue_entry(struct kretprobe_instance *instance,
			 struct pt_regs *regs)
{
	struct probe_record *record = (struct probe_record *)instance->data;
	struct urb *urb = (struct urb *)regs_get_kernel_argument(regs, 1);

	record->endpoint = 0;
	if (!urb || !READ_ONCE(urb->ep) || !READ_ONCE(urb->dev))
		return 0;

	record->endpoint = READ_ONCE(urb->ep->desc.bEndpointAddress);
	if (record->endpoint != 0x81)
		return 0;
	record->device = READ_ONCE(urb->dev->devnum);
	record->length = READ_ONCE(urb->transfer_buffer_length);
	return 0;
}

static int enqueue_return(struct kretprobe_instance *instance,
			  struct pt_regs *regs)
{
	struct probe_record *record = (struct probe_record *)instance->data;

	if (record->endpoint == 0x81 && __ratelimit(&t2_probe_limit))
		pr_info("t2_j152f_vhci_probe: enqueue ep=81 dev=%u len=%u rc=%ld\n",
			record->device, record->length,
			(long)regs_return_value(regs));
	return 0;
}

static int data_in_entry(struct kretprobe_instance *instance,
			 struct pt_regs *regs)
{
	struct probe_record *record = (struct probe_record *)instance->data;
	struct bce_vhci_urb *vurb =
		(struct bce_vhci_urb *)regs_get_kernel_argument(regs, 0);
	struct urb *urb;

	record->endpoint = 0;
	if (!vurb || !READ_ONCE(vurb->urb) || !READ_ONCE(vurb->q))
		return 0;
	urb = READ_ONCE(vurb->urb);
	record->endpoint = READ_ONCE(vurb->q->endp_addr);
	if (record->endpoint != 0x81)
		return 0;
	record->device = READ_ONCE(urb->dev->devnum);
	record->length = READ_ONCE(urb->transfer_buffer_length);
	return 0;
}

static int data_in_return(struct kretprobe_instance *instance,
			  struct pt_regs *regs)
{
	struct probe_record *record = (struct probe_record *)instance->data;

	if (record->endpoint == 0x81 && __ratelimit(&t2_probe_limit))
		pr_info("t2_j152f_vhci_probe: IN request ep=81 dev=%u len=%u rc=%ld\n",
			record->device, record->length,
			(long)regs_return_value(regs));
	return 0;
}

static int complete_entry(struct kprobe *probe, struct pt_regs *regs)
{
	struct bce_vhci_urb *vurb =
		(struct bce_vhci_urb *)regs_get_kernel_argument(regs, 0);
	struct urb *urb;
	struct bce_vhci_transfer_queue *queue;
	u8 endpoint;
	int status;

	if (!vurb || !READ_ONCE(vurb->urb) || !READ_ONCE(vurb->q))
		return 0;
	urb = READ_ONCE(vurb->urb);
	queue = READ_ONCE(vurb->q);
	endpoint = READ_ONCE(queue->endp_addr);
	if (endpoint != 0x81)
		return 0;
	status = (int)regs_get_kernel_argument(regs, 1);
	if (__ratelimit(&t2_probe_limit))
		pr_info("t2_j152f_vhci_probe: completion ep=81 dev=%u len=%u actual=%u status=%d\n",
			READ_ONCE(urb->dev->devnum),
			READ_ONCE(urb->transfer_buffer_length),
			READ_ONCE(urb->actual_length), status);
	return 0;
}

static struct kretprobe enqueue_probe = {
	.kp.symbol_name = "bce_vhci_urb_enqueue",
	.entry_handler = enqueue_entry,
	.handler = enqueue_return,
	.data_size = sizeof(struct probe_record),
	.maxactive = 32,
};

static struct kretprobe data_in_probe = {
	.kp.symbol_name = "bce_vhci_urb_data_transfer_in",
	.entry_handler = data_in_entry,
	.handler = data_in_return,
	.data_size = sizeof(struct probe_record),
	.maxactive = 32,
};

static struct kprobe complete_probe = {
	.symbol_name = "bce_vhci_urb_complete",
	.pre_handler = complete_entry,
};

static int __init t2_j152f_vhci_probe_init(void)
{
	int ret;

	ret = register_kretprobe(&enqueue_probe);
	if (ret)
		return ret;
	ret = register_kretprobe(&data_in_probe);
	if (ret)
		goto err_enqueue;
	ret = register_kprobe(&complete_probe);
	if (ret)
		goto err_data_in;

	pr_info("t2_j152f_vhci_probe: watching VHCI endpoint 0x81 enqueue, IN request, and completion\n");
	return 0;

err_data_in:
	unregister_kretprobe(&data_in_probe);
err_enqueue:
	unregister_kretprobe(&enqueue_probe);
	return ret;
}

static void __exit t2_j152f_vhci_probe_exit(void)
{
	unregister_kprobe(&complete_probe);
	unregister_kretprobe(&data_in_probe);
	unregister_kretprobe(&enqueue_probe);
	pr_info("t2_j152f_vhci_probe: stopped\n");
}

module_init(t2_j152f_vhci_probe_init);
module_exit(t2_j152f_vhci_probe_exit);

MODULE_AUTHOR("OpenAI");
MODULE_DESCRIPTION("Temporary endpoint 0x81 VHCI diagnostic probes for J152F");
MODULE_LICENSE("GPL");
MODULE_VERSION("0.01");
