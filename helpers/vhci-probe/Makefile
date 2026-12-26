obj-m += t2_j152f_vhci_probe.o

ccflags-y += -I$(src)/../../modules/t2bce-input/t2bce_vhci
ccflags-y += -I$(src)/../../modules/t2bce-input/t2bce_core/include

.PHONY: all clean

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
