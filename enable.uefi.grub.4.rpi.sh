#!/bin/sh
PATH=/bin:/sbin:/usr/sbin:/usr/sbin
export PATH

# ATM we focus on Raspberry Pi hardware only
# instead of /proc one can also use sysfs -> /sys/firmware/devicetree/base/model
grep Raspberry /proc/device-tree/model > /dev/null
if [ $? -ne 0 ]
then
	echo " Does not look like we are an Raspberry Pi hardware"
	echo " Please x-check"
	echo " Fading away for now"
	exit 1
fi

# Pseude devices which should not cause harm
# but also help to not destroy anything 
MYPIHW=1
MYUEFIFWLINK=""
MYUEFIFW=""
MYDEV=/dev/MYDEV
MYPART1=`echo $MYDEV|sed 's/$/p1/g'`

# UEFI settings which are written directly into RPI_EFI.fd (see further below)
# so that no monitor/keyboard is needed after the first boot
# Override them via environment, e.g. UEFI_RAM_LIMIT_3GB=1 ./enable.uefi.grub.4.rpi.sh
# UEFI_RAM_LIMIT_3GB:     0 = 3GB RAM limit disabled, 1 = enabled
# UEFI_SYSTEM_TABLE_MODE: 0 = ACPI, 1 = ACPI + DeviceTree, 2 = DeviceTree
# UEFI_CONFIGURE:         set to 0 to skip this step completely
UEFI_RAM_LIMIT_3GB=${UEFI_RAM_LIMIT_3GB:-0}
UEFI_SYSTEM_TABLE_MODE=${UEFI_SYSTEM_TABLE_MODE:-1}
UEFI_CONFIGURE=${UEFI_CONFIGURE:-1}

# Are we on Debian'ish
which apt > /dev/null 
if [ $? -ne 0 ]
then
	echo " We are very likely not on the right operating system"
	echo " Better to bail out now"
	exit 1
fi

# some more checks
mount|grep 'boot/firmware' > /dev/null 
if [ $? -ne 0 ]
then
	echo " Something is not right here"
	echo " Safe exit here"
	exit 1
else
	MYPART1=`mount|grep 'boot/firmware' |awk '{print $1}'`
	MYDEV=`echo $MYPART1| sed 's/p1$//'`
fi

# for now we need the command strings
which strings > /dev/null 2>&1
if [ $? -ne 0 ]
then
        echo " We need  the package binutils"
	apt update && apt -y install binutils
fi

# which PI HW model do we have?
# only 3 and 4 are supported
MYPIHW=`cat /proc/device-tree/model | strings | grep Raspberry | sed -e 's/Compute Module//g' | awk '{print $3}'`
case $MYPIHW in
	3)
	MYUEFIFWLINK=https://github.com/pftf/RPi3/releases/download/v1.50/RPi3_UEFI_Firmware_v1.50.zip
	;;
	4|400)
	MYUEFIFWLINK=https://github.com/pftf/RPi4/releases/download/v1.50/RPi4_UEFI_Firmware_v1.50.zip
	;;
	*)
	echo " This hardware model - $MYPIHW - is not supported"
	exit 1
	;;
esac

MYUEFIFW=`basename $MYUEFIFWLINK`

# Getting up-to-date
apt update && apt -y upgrade

# install wget and unzip for downloading and unpacking the efi firmware files
# python3 is needed to pre-configure the UEFI settings in RPI_EFI.fd
apt -y install wget unzip python3

# now install the needed packages for the actual boot
apt -y install grub2-common grub-efi-arm64-bin grub-efi-arm64 grub-efi-arm64-signed grub-common

# Not sure if we really need the stuff in /boot/firmware but it does not harm to save it
# We do the saving in an new directory and will later bind-mount it
# We will re-use the partition for the EFI setup
umount /boot/firmware
mkdir /tmp/mnt
mount $MYPART1 /tmp/mnt
cd /tmp/mnt
mkdir /boot/firmware.ORIG
cp -a * /boot/firmware.ORIG
sync
cd
umount /tmp/mnt
mount --bind /boot/firmware.ORIG /boot/firmware

# Now changed the type of partition 1 to "uefi" and also mark it as bootable
# the latter is probably not needed - but does not harm and could be handy for reinstallations
fdisk $MYDEV << EOF
a
1
t
1
ef
w
EOF

# Tell the kernel to reload the new partition table .. just in case
partprobe
# create a filesystem on the EFI partition 
mkfs.fat -n EFI $MYPART1

# Creating the mountpoint for EFI and make a backup of the /etc/fstab
cp /etc/fstab /etc/fstab.ORIG
mkdir /boot/efi
# if the fstab uses filesystem labels instead of devices
grep 'boot/firmware' /etc/fstab |grep LABEL > /dev/null
if [ $? -eq 0 ]
then
	grep -v 'boot/firmware' /etc/fstab > /tmp/myfstab
	grep 'boot/firmware' /etc/fstab | sed 's/LABEL=.[A-Z]* /LABEL=EFI /' >> /tmp/myfstab
	cp /tmp/myfstab /etc/fstab
fi
# and changing the mountpoint ... after all that fs label stuff
perl -pi -e 's/firmware/efi/g' /etc/fstab
# You may want to change the mount options as well from "default" -> "noexec,nodev,noatime"

# Add the bind mount for /boot/firmware
echo '/boot/firmware.ORIG /boot/firmware none defaults,bind 0 0' >> /etc/fstab

# Your systemd may want be properly be informed about the content change of /etc/fstab
systemctl daemon-reload 

# mount the EFI filesystem
mount $MYPART1 /boot/efi
# actually a "mount -a" should now work as well

# Get the UEFI firmeware files for the RPiv4 family
cd
wget -nd $MYUEFIFWLINK
# and place it under /boot/efi
cd /boot/efi
unzip /root/$MYUEFIFW

# Pre-configure the UEFI settings
# The firmware keeps its settings (NVRAM variables) inside RPI_EFI.fd itself.
# The shipped file has an empty variable store, so the compiled-in defaults apply
# (RPi4: 3GB RAM limit on, SystemTable = ACPI). We simply add the variables
# the setup menu would write: Device Manager -> Raspberry Pi Configuration
# -> Advanced Configuration -> "Limit RAM to 3 GB" and "System Table Selection".
if [ "$UEFI_CONFIGURE" -eq 1 ]
then
	cp /boot/efi/RPI_EFI.fd /boot/firmware.ORIG/RPI_EFI.fd.vanilla
	python3 - /boot/efi/RPI_EFI.fd "$UEFI_RAM_LIMIT_3GB" "$UEFI_SYSTEM_TABLE_MODE" << 'EOF'
import struct, sys, uuid

fd_file, ram_limit, table_mode = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if ram_limit not in (0, 1) or table_mode not in (0, 1, 2):
    sys.exit(" Invalid UEFI setting values")

# gEfiAuthenticatedVariableGuid - signature of the variable store header
STORE_GUID = uuid.UUID("aaf32c78-947b-439a-a180-2e144ec37792").bytes_le
# gConfigDxeFormSetGuid - vendor GUID of the Raspberry Pi config variables
CONFIG_GUID = uuid.UUID("cd7cc258-31db-22e6-9f22-63b0b8eed6b5").bytes_le
ATTRS = 0x7        # NON_VOLATILE | BOOTSERVICE_ACCESS | RUNTIME_ACCESS
VAR_ADDED = 0x3F
VAR_DELETED = 0xFD # cleared bit marks a variable as deleted
HDR = struct.Struct("<HBBIQ16sIII16s")  # AUTHENTICATED_VARIABLE_HEADER (60 bytes)

data = bytearray(open(fd_file, "rb").read())
store = data.find(STORE_GUID)
if store < 0 or data.find(STORE_GUID, store + 1) >= 0:
    sys.exit(" Could not find a unique UEFI variable store in " + fd_file)
size, fmt, state = struct.unpack_from("<IBB", data, store + 16)
if fmt != 0x5A or state != 0xFE:
    sys.exit(" UEFI variable store is not formatted/healthy")
end = store + size
pos = store + 28   # sizeof(VARIABLE_STORE_HEADER)

def walk():
    # yield (offset, state, name, data) for every record in the store
    p = pos
    while p + HDR.size <= end:
        start_id, st, _, _, _, _, _, nsz, dsz, guid = HDR.unpack_from(data, p)
        if start_id != 0x55AA:
            return p
        name = data[p + HDR.size:p + HDR.size + nsz].decode("utf-16-le").rstrip("\0")
        val = bytes(data[p + HDR.size + nsz:p + HDR.size + nsz + dsz])
        yield p, st, name, guid, val
        p = (p + HDR.size + nsz + dsz + 3) & ~3
    return p

def set_var(name, value):
    global free
    val = struct.pack("<I", value)
    for p, st, n, guid, v in walk():
        if n == name and guid == CONFIG_GUID and st in (0x3F, 0x3E):
            if v == val:
                print(" UEFI setting %s is already %d" % (name, value))
                return
            data[p + 2] = st & VAR_DELETED
    raw_name = (name + "\0").encode("utf-16-le")
    rec = HDR.pack(0x55AA, VAR_ADDED, 0, ATTRS, 0, bytes(16), 0,
                   len(raw_name), len(val), CONFIG_GUID) + raw_name + val
    if free + len(rec) > end or any(b != 0xFF for b in data[free:free + len(rec)]):
        sys.exit(" Not enough free space in the UEFI variable store")
    data[free:free + len(rec)] = rec
    free = (free + len(rec) + 3) & ~3
    print(" UEFI setting %s set to %d" % (name, value))

# find the first free byte after the last record
gen = walk()
try:
    while True:
        next(gen)
except StopIteration as e:
    free = e.value

set_var("RamLimitTo3GB", ram_limit)
set_var("SystemTableMode", table_mode)
open(fd_file, "wb").write(data)
EOF
	if [ $? -ne 0 ]
	then
		echo " Pre-configuring the UEFI settings failed - restoring the original RPI_EFI.fd"
		echo " Please do the UEFI configuration manually after the reboot"
		cp /boot/firmware.ORIG/RPI_EFI.fd.vanilla /boot/efi/RPI_EFI.fd
	fi
	sync
fi

# Ok, we need to create that one directory ...
mkdir /boot/efi/EFI

# Install grub also to the removable media path /boot/efi/EFI/BOOT/BOOTAA64.EFI
# The UEFI firmware boots that file by default if no (valid) boot entry exists,
# so no manual boot entry setup in the UEFI menu is needed anymore.
# Tell debconf as well, so that future grub package updates keep that copy current
echo "grub-efi-arm64 grub2/force_efi_extra_removable boolean true" | debconf-set-selections

# And now can install grub and automagically create a grub.cfg
grub-install --force-extra-removable
update-grub

# The signed grub image looks for its grub.cfg next to itself. grub-install only
# writes that small grub.cfg (it just locates /boot/grub via the filesystem UUID)
# into the distribution directory, e.g. /boot/efi/EFI/debian, so copy it over
for MYGRUBCFG in /boot/efi/EFI/*/grub.cfg
do
	case $MYGRUBCFG in
		*/BOOT/grub.cfg) ;;
		*) [ -f "$MYGRUBCFG" ] && cp "$MYGRUBCFG" /boot/efi/EFI/BOOT/grub.cfg && break ;;
	esac
done

# Thats it - the UEFI firmware will boot /boot/efi/EFI/BOOT/BOOTAA64.EFI by default
# Optionally you can still add a dedicated boot entry in the UEFI menu
