#!/bin/bash

# This is a simple shell script to build the ZMK firmware using the
# zmk vscode docker container (see https://zmk.dev/docs/development/setup).
# The script can also flash the firmware (-f) to any attached and flashable
# devices and install/update the zmk firmware (-i/-u) and development
# environment.

# It will build the firmware for the devices specified in the "devices" list
# in the script. The devices are identified by their usb serial numbers and
# mapped to "shield mcu" pairs, eg. "cradio_left nice_nano_v2"
# and "cradio_right nice_nano_v2". The script will build the firmware for each
# device based on the corresponding shield and mcu and save the resulting UF2
# firmware files to the zmk-config/firmware directory with names like
# "zmk_cradio_left_nice_nano_v2.uf2" and "zmk_cradio_right_nice_nano_v2.uf2".

# The script should be run from the base directory of your zmk config
# (eg. zmk-config/) and will use the config files in the "config" subdirectory.
# It uses the west tool to build the firmware and copies the resulting UF2
# files to the zmk-config/firmware directory.

# If running outside the zmk docker container - this script will start and
# run the script inside the container (requires the vscode devcontainer cli
# installed:
# - https://code.visualstudio.com/docs/devcontainers/devcontainer-cli).

set -e  # Exit on any error

# Map device usb serial numbers reported by lsusb to "shield mcu" pairs, eg:
# "cradio_left nice_nano_v2" and "cradio_right nice_nano_v2". The script will
# use these pairs to determine which firmware to build for each device.
# The device serial numbers are available when the device is connected by
# usb and in bootloader mode by running "lsusb -v" or "udevadm info" on
# the device, eg:
#   udevadm info --name=/dev/sda | grep SERIAL
declare -A DEVICES

FIRMWARE=firmware  # Name of directory to put the resulting UF2 firmware files
ZMKDIR=zmk  # Where to put the zmk source code (subdir of $CONFIGDIR)
ZMKREPO=https://github.com/zmkfirmware/zmk.git  # Where to get the zmk source code
ZMKBRANCH=main  # Which branch of the zmk source code to use

VOLUME=zmk-config  # The name of the zmk-config docker volume

# Overload or append devices from an optional config file
# Can also be used to override any of the config variables above.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
if [ -f "$SCRIPT_DIR/build.sh.devices" ]; then
    source "$SCRIPT_DIR/build.sh.devices"
fi

# The location of my zmk config and source directories on the host computer
CONFIGDIR=$PWD  # This will be mounted as the zmk-config volume in the container

# Directory locations inside the zmk devcontainer
WORKSPACE=/workspaces/zmk
MYCONFIG=/workspaces/zmk-config  # Where the zmk-config volume will be mounted

log() { echo -e "\033[0;33m### $@\033[0m"; }
alert() { echo -e "\033[0;35m### $@\033[0m"; }
warn() { echo -e "\033[0;31m### $@\033[0m" 1>&2; }

Usage() {
    echo "Usage: $0 [-c] [-u] [-i] [-f]"
    echo "  -c  Clean the build directory before building the firmware"
    echo "  -u  Update zmk and the build environment (git pull; west update)"
    echo "  -i  (re-)Install the zmk build environment and devcontainer"
    echo "  -f  Flash the firmware to the devices"
    echo "  -x  Debug: print each command before executing it"
    exit 1
}
options="$@"
isopt() { [[ "$options" =~ $1 ]] && echo yes || echo no; }


# Process command line options
[[ $(isopt -[^ciufx]) == "yes" ]] && Usage  # Unknow option
clean=$(isopt -c)       # Clean the build directory before building
install=$(isopt -i)     # Install zmk software and the build environment
update=$(isopt -u)      # Update zmk software and the build environment
flash=$(isopt -f)       # Flash the firmware to the devices
build=yes               # Build/compile the firmware

[[ $(isopt -x) == "yes" ]] && set -x  # Debug: print each command before executing it


if [ -z "${DEVICES[*]}" ]; then
    warn "Error: No devices provided." && exit 1
fi


# Generate a firmware filename based on the shield and mcu, eg:
# "zmk_cradio_left_nice_nano_v2.uf2" and "zmk_cradio_right_nice_nano_v2.uf2".
firmware_filename() {
    shield=$1
    mcu=$2
    echo "zmk_${shield}_${mcu}.uf2"
}


# Create the zmk-config docker volume (delete first if it already exists)
# The current directory will be mounted as the "zmk-config" volume
#
# This is run on the host computer.
create_docker_volume() {
    volume=$1
    directory=$2
    # Check if the docker volume already exists
    if docker volume inspect "$volume" > /dev/null 2>&1; then
        # Remove the existing docker volume
        log "Deleting existing '$volume' docker volume..."
        id=$(  # Try deleting the volume - get the container id if in use
            docker volume rm "$volume" 2>&1 | \
            sed -n 's/^Error.*: volume is in use - \[\([0-9a-f]*\)\]$/\1/p'
        )
        if [ -n "$id" ]; then
            log "Stopping and removing container using '$volume' docker volume..."
            docker stop $id > /dev/null || /bin/true  # Stop the container using the volume
            docker rm $id > /dev/null   # Remove the container using the volume
            docker volume rm "$volume" > /dev/null  # Remove the volume
        fi
    fi
    log "Creating '$volume' docker volume bound to '$directory'..."
    docker volume create --driver local -o o=bind -o type=none -o device="$directory" "$volume"
}


# Install or re-install the zmk build environment and devcontainer
#
# This is run on the host computer.
install_zmk_devcontainer() {
    # See https://zmk.dev/docs/development/setup/docker
    # Requires docker, vscode and the vscode devcontainer cli
    # Remove the existing zmk source code directory
    if [ -d "$ZMKDIR" ]; then
        log "Removing existing '$ZMKDIR' files..."
        /bin/rm -rf $ZMKDIR
    fi
    # Install the zmk source code - clone the zmk repo
    log "git clone -b '$ZMKBRANCH' '$ZMKREPO' '$ZMKDIR'"
    git clone -b "$ZMKBRANCH" "$ZMKREPO" "$ZMKDIR"

    # Add the remoteUser property to the devcontainer.json file if it doesn't exist
    # This prevents vscode from running the devcontainer as root and creating files
    # owned by root on the host system.
    if ! grep -q "remoteUser" "$ZMKDIR/.devcontainer/devcontainer.json"; then
        sed -i "2i  \"remoteUser\": \"$UID\"," "$ZMKDIR/.devcontainer/devcontainer.json"
    fi

    # Create the zmk-config docker volume (will delete first if it already exists)
    create_docker_volume $VOLUME $CONFIGDIR

    # Build the vscode devcontainer
    log "Building the zmk devcontainer..."
    pushd "$ZMKDIR"
    devcontainer build --workspace-folder . || (warn "Install failed."; exit 2)
    popd
}


# Update the zmk source code from the git repo.
#
# This is run on the host computer.
update_zmk_software() {
    pushd "$ZMKDIR" || (warn "Error: '$ZMKDIR' directory not found. Run '$0 -i' to install." && exit 1)
    log "Update zmk source code..."
    git pull  # Update the zmk source code
    popd
}


# Run this script again inside the devcontainer.
#
# This is run on the host computer.
run_devcontainer() {
    # Now re-run this script inside the devcontainer to install/update/build
    pushd "$ZMKDIR" || (warn "Error: '$ZMKDIR' directory not found. Run '$0 -i' to install." && exit 1)
    alert "Running build inside the '$ZMKDIR' devcontainer..."
    # Start the devcontainer (id is empty if the container is already running)
    id=$(devcontainer up --workspace-folder . | sed -n 's/^.*Start: Run: docker start \([0-9a-f]*\).*$/\1/p')
    # Run this script again inside the devcontainer
    devcontainer exec --workspace-folder . $@
    if [ -n "$id" ]; then
        docker stop $id > /dev/null  # Stop the container if we started it
    fi
    alert "Leaving the zmk devcontainer."
    popd
}


# Save a copy of the built firmware files to the $FIRMWARE directory, eg:
# - cp zmk/app/build/cradio_left/zephyr/zmk.uf2 firmware/zmk_cradio_left_nice_nano_v2.uf2
# - cp zmk/app/build/cradio_right/zephyr/zmk.uf2 firmware/zmk_cradio_right_nice_nano_v2.uf2
#
# This is run on the host computer.
save_firmware_files() {
    [ ! -d "$FIRMWARE" ] && mkdir -p "$FIRMWARE"
    log "Saving firmware files to '$FIRMWARE' directory..."
    for shield_mcu in "${DEVICES[@]}"; do  # For each device in the devices list
        shield=${shield_mcu%% *}  # The first word in $shield_mcu. eg. "cradio_left"
        cp -upv \
            "$ZMKDIR/app/build/$shield/zephyr/zmk.uf2" \
            "$FIRMWARE/$(firmware_filename $shield_mcu)"
    done
    ls -lR "$FIRMWARE"
}


# Flash a firmware file to a device identified by usb serial number
# The device must be in bootloader mode and found at /dev/disk/by-id/usb-<serial>
# Relies on the device being automatically mounted by the system.
#
# This is run on the host computer.
flash_device() {
    filename="$1"
    serial="$2"  # The usb serial number of the device
    device=$(readlink -e "/dev/disk/by-id/usb-$serial" || true)  # eg. /dev/sda
    if [ -z "$device" ]; then
        return 1  # Device is not connected
    fi
    # Check if the device is mounted
    mount=$(findmnt -n -o TARGET --source $device 2>/dev/null || true)
    if [ -z "$mount" ]; then
        return 1
    fi
    if [ ! -f "$filename" ]; then
        warn "Error: $filename not found." && exit 1
    fi
    echo
    log "Found device $serial at $device mounted at $mount"
    # Copy the firmware to the device
    log "Copying $filename to device..."
    cp -v "$filename" "$mount/$(basename $filename)"
    # The device will automatically reboot after the new firmware is copied.
    log "Firmware flashed successfully."
    log "Your keyboard is now automatically rebooting into your new firmware."
    return 0
}


# Wait for the device to be mounted and flash the firmware
#
# This is run on the host computer.
flash_device_wait() {
    log "Connect your keyboard to the computer and activate bootloader mode."
    log "Searching for devices to flash firmware..."
    for i in {20..0}; do  # Wait up to 20 seconds for the devices to be mounted
        for j in {5..1}; do  # Check for devices every 0.2 seconds
            for serial in "${!DEVICES[@]}"; do  # Check each device in the devices list
                # Flash firmware to any device that is connected and mounted
                filename="$FIRMWARE/$(firmware_filename ${DEVICES[$serial]})"
                if flash_device "$filename" "$serial"; then
                    return 0
                fi
            done
            sleep 0.2
        done
        echo -n "${i}..."
    done
    warn "Timeout waiting for devices to flash firmware."
    exit 1  # No devices found
}


# The following two functions are only used when running inside the
# devcontainer to build the firmware and fix file permissions.

# Run inside the docker devcontainer to build, install and
# update the zmk firmware and zephyr-based dev environment.
build_firmware_in_devcontainer() {
    # This function must be run INSIDE the devcontainer
    cd "$WORKSPACE"
    if [ "$install" = "yes" ]; then
        log "Install zmk build environment (west init)..."
        west init -l app/  # Initialize the zmk build environment
        west update  # Update the zmk build environment (including zephyr)
    fi
    if [ "$update" = "yes" ]; then
        log "Update the build environment (west update)..."
        west update  # Update the zmk build environment (including zephyr)
    fi
    if [ "$build" == "yes" ]; then
        # Build the firmware for the specified devices
        pushd ./app
        # For each shield and mcu in the devices list
        for shield_mcu in "${DEVICES[@]}"; do  # eg. "cradio_left nice_nano_v2"
            shield=${shield_mcu%% *}  # eg. "cradio_left"
            mcu=${shield_mcu##* }  # eg. "nice_nano_v2"
            if [ -d build/$shield -a "$clean" != "yes" ]; then
                # Perform a build without cleaning
                log "Building ${shield}_${mcu}..."
                west build -d build/$shield
            else
                # Perform a full build from clean
                log "Building ${shield}_${mcu}..."
                west build -d build/$shield -p -b $mcu -- \
                    -DSHIELD=$shield -DZMK_CONFIG=$MYCONFIG/config
            fi
        done
        popd
    fi
}


# Run inside the docker devcontainer before exiting to ensure all the build
# files are owned by the real user on the host system.
fix_file_permissions() {
    # Set ownership of all files in the workspace to the owner of the workspace directory.
    # This *should* be the real user on the host system.
    log "Resetting ownership of '$WORKSPACE' files..."
    chown -R $(stat -c %u:%g "$WORKSPACE") "$WORKSPACE"
}


if [ -d "$WORKSPACE" ]; then
    # The script is running in the devcontainer: just run the firmware build
    # trap fix_file_permissions EXIT  # Run the fixup function on script exit

    build_firmware_in_devcontainer
else
    # The script is running on the host computer to setup the build
    # environment, before running the build function in the devcontainer.

    # Check that the zmk-config directory exists
    if [ ! -d "$CONFIGDIR/config" ]; then
        warn "Error: '$CONFIGDIR/config' directory not found." 1>&2
        log "Run '$0' in your zmk config base directory." 1>&2
        log "See https://zmk.dev/docs/user-setup to create a new config." 1>&2
        exit 1
    fi
    cd "$CONFIGDIR"

    log "DEVICES: ${DEVICES[*]}"

    [ "$install" = "yes" ] && install_zmk_devcontainer

    [ "$update" = "yes" ] && update_zmk_software

    # Run this script again inside the devcontainer
    run_devcontainer "$MYCONFIG/build.sh" $@

    save_firmware_files

    [ "$flash" = "yes" ] && flash_device_wait

    exit 0
fi
