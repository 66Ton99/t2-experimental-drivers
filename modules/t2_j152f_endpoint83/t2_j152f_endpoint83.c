// SPDX-License-Identifier: GPL-2.0-only
/* Direct USB driver for the J152F boot-mouse endpoint 0x83. */

#include <linux/atomic.h>
#include <linux/hid.h>
#include <linux/input.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/usb.h>

#define T2_J152F_VENDOR 0x05ac
#define T2_J152F_PRODUCT 0x0340
#define T2_J152F_INTERFACE 2
#define T2_J152F_REPORT_ID 0x02
#define T2_J152F_ENABLE_REPORT_SIZE 2
#define T2_J152F_MAX_REPORTS_LOGGED 8

struct t2_j152f_endpoint83 {
	struct usb_device *udev;
	struct usb_interface *interface;
	struct urb *urb;
	struct input_dev *input;
	void *buffer;
	dma_addr_t buffer_dma;
	unsigned int buffer_size;
	u8 endpoint;
	atomic_t report_count;
};

static void t2_j152f_endpoint83_complete(struct urb *urb)
{
	struct t2_j152f_endpoint83 *probe = urb->context;
	const u8 *data = urb->transfer_buffer;
	int count;

	if (urb->status == 0 && urb->actual_length > 0) {
		count = atomic_inc_return(&probe->report_count);
		if (count <= T2_J152F_MAX_REPORTS_LOGGED || count % 100 == 0)
			dev_info(&probe->interface->dev,
				 "endpoint 0x83 report #%d id=0x%02x bytes=%u\n",
				 count, data[0], urb->actual_length);

		if (urb->actual_length >= 4 && data[0] == T2_J152F_REPORT_ID) {
			input_report_key(probe->input, BTN_LEFT, !!(data[1] & 0x01));
			input_report_key(probe->input, BTN_RIGHT, !!(data[1] & 0x02));
			input_report_rel(probe->input, REL_X, (s8)data[2]);
			input_report_rel(probe->input, REL_Y, (s8)data[3]);
			input_sync(probe->input);
		}
	} else if (urb->status && urb->status != -ENOENT &&
		   urb->status != -ECONNRESET && urb->status != -ESHUTDOWN) {
		dev_warn_ratelimited(&probe->interface->dev,
				     "endpoint 0x83 URB status=%d\n", urb->status);
	}

	if (urb->status == -ENOENT || urb->status == -ECONNRESET ||
	    urb->status == -ESHUTDOWN)
		return;

	if (usb_submit_urb(urb, GFP_ATOMIC))
		dev_warn_ratelimited(&probe->interface->dev,
				     "could not resubmit endpoint 0x83 URB\n");
}

static int t2_j152f_endpoint83_enable_multitouch(struct t2_j152f_endpoint83 *probe)
{
	const u8 report_template[T2_J152F_ENABLE_REPORT_SIZE] = {
		T2_J152F_REPORT_ID,
		0x01,
	};
	u8 *report;
	int ifnum = probe->interface->cur_altsetting->desc.bInterfaceNumber;
	int ret;

	report = kmemdup(report_template, sizeof(report_template), GFP_KERNEL);
	if (!report)
		return -ENOMEM;
	ret = usb_control_msg(probe->udev, usb_sndctrlpipe(probe->udev, 0),
			      HID_REQ_SET_REPORT,
			      USB_DIR_OUT | USB_TYPE_CLASS | USB_RECIP_INTERFACE,
			      (HID_FEATURE_REPORT + 1) << 8 | T2_J152F_REPORT_ID,
			      ifnum, report, sizeof(report_template), USB_CTRL_SET_TIMEOUT);
	kfree(report);
	if (ret < 0)
		dev_info(&probe->interface->dev,
			 "multitouch-enable feature report returned %d; polling continues\n",
			 ret);
	else
		dev_info(&probe->interface->dev,
			 "multitouch-enable feature report completed (%d bytes)\n", ret);

	return 0;
}

static int t2_j152f_endpoint83_probe(struct usb_interface *interface,
				     const struct usb_device_id *id)
{
	struct usb_host_interface *alt = interface->cur_altsetting;
	struct usb_endpoint_descriptor *endpoint = NULL;
	struct t2_j152f_endpoint83 *probe;
	struct input_dev *input;
	int buffer_size;
	int ret;
	int i;

	if (alt->desc.bInterfaceNumber != T2_J152F_INTERFACE)
		return -ENODEV;

	for (i = 0; i < alt->desc.bNumEndpoints; i++) {
		struct usb_endpoint_descriptor *candidate = &alt->endpoint[i].desc;

		if (usb_endpoint_is_int_in(candidate)) {
			endpoint = candidate;
			break;
		}
	}
	if (!endpoint || endpoint->bEndpointAddress != 0x83)
		return -ENODEV;

	probe = kzalloc(sizeof(*probe), GFP_KERNEL);
	if (!probe)
		return -ENOMEM;
	probe->udev = usb_get_dev(interface_to_usbdev(interface));
	probe->interface = interface;
	probe->endpoint = endpoint->bEndpointAddress;
	atomic_set(&probe->report_count, 0);

	buffer_size = usb_endpoint_maxp(endpoint);
	if (buffer_size < 8)
		buffer_size = 8;
	probe->buffer_size = buffer_size;
	probe->buffer = usb_alloc_coherent(probe->udev, probe->buffer_size,
					   GFP_KERNEL, &probe->buffer_dma);
	if (!probe->buffer) {
		ret = -ENOMEM;
		goto err_put_dev;
	}

	probe->urb = usb_alloc_urb(0, GFP_KERNEL);
	if (!probe->urb) {
		ret = -ENOMEM;
		goto err_free_buffer;
	}

	input = input_allocate_device();
	if (!input) {
		ret = -ENOMEM;
		goto err_free_urb;
	}
	probe->input = input;
	input->name = "Apple T2 Trackpad";
	input->phys = "usb-t2-j152f/endpoint83";
	input->id.bustype = BUS_USB;
	input->id.vendor = T2_J152F_VENDOR;
	input->id.product = T2_J152F_PRODUCT;
	input->dev.parent = &interface->dev;
	input_set_capability(input, EV_KEY, BTN_LEFT);
	input_set_capability(input, EV_KEY, BTN_RIGHT);
	input_set_capability(input, EV_REL, REL_X);
	input_set_capability(input, EV_REL, REL_Y);

	ret = input_register_device(input);
	if (ret)
		goto err_free_input;

	usb_set_intfdata(interface, probe);
	t2_j152f_endpoint83_enable_multitouch(probe);
	usb_fill_int_urb(probe->urb, probe->udev,
			 usb_rcvintpipe(probe->udev, probe->endpoint),
			 probe->buffer, probe->buffer_size,
			 t2_j152f_endpoint83_complete, probe,
			 endpoint->bInterval);
	probe->urb->transfer_dma = probe->buffer_dma;
	probe->urb->transfer_flags |= URB_NO_TRANSFER_DMA_MAP;

	ret = usb_submit_urb(probe->urb, GFP_KERNEL);
	if (ret) {
		dev_err(&interface->dev, "could not start endpoint 0x83 polling: %d\n", ret);
		usb_set_intfdata(interface, NULL);
		input_unregister_device(input);
		goto err_free_urb;
	}

	dev_info(&interface->dev,
		 "J152F trackpad pointer active on endpoint 0x83; report payloads are not logged\n");
	return 0;

err_free_input:
	input_free_device(input);
err_free_urb:
	usb_free_urb(probe->urb);
err_free_buffer:
	usb_free_coherent(probe->udev, probe->buffer_size, probe->buffer,
			  probe->buffer_dma);
err_put_dev:
	usb_put_dev(probe->udev);
	kfree(probe);
	return ret;
}

static void t2_j152f_endpoint83_disconnect(struct usb_interface *interface)
{
	struct t2_j152f_endpoint83 *probe = usb_get_intfdata(interface);

	if (!probe)
		return;
	usb_set_intfdata(interface, NULL);
	usb_kill_urb(probe->urb);
	dev_info(&interface->dev, "endpoint 0x83 trackpad stopped after %d reports\n",
		 atomic_read(&probe->report_count));
	input_unregister_device(probe->input);
	usb_free_urb(probe->urb);
	usb_free_coherent(probe->udev, probe->buffer_size, probe->buffer,
			  probe->buffer_dma);
	usb_put_dev(probe->udev);
	kfree(probe);
}

static const struct usb_device_id t2_j152f_endpoint83_ids[] = {
	{ USB_DEVICE_AND_INTERFACE_INFO(T2_J152F_VENDOR, T2_J152F_PRODUCT,
					USB_CLASS_HID, USB_INTERFACE_SUBCLASS_BOOT,
					USB_INTERFACE_PROTOCOL_MOUSE) },
	{ }
};
MODULE_DEVICE_TABLE(usb, t2_j152f_endpoint83_ids);

static struct usb_driver t2_j152f_endpoint83_driver = {
	.name = "t2_j152f_endpoint83",
	.id_table = t2_j152f_endpoint83_ids,
	.probe = t2_j152f_endpoint83_probe,
	.disconnect = t2_j152f_endpoint83_disconnect,
};
module_usb_driver(t2_j152f_endpoint83_driver);

MODULE_AUTHOR("Codex");
MODULE_DESCRIPTION("Apple T2 J152F trackpad driver for USB endpoint 0x83");
MODULE_VERSION("1.0");
MODULE_LICENSE("GPL");
