#!/usr/bin/env python3
"""
monitor_brightness.py - Real-time monitor for ROG Ally LED brightness & hardware level.

Tracks /sys/class/leds/*:rgb:joystick_rings/brightness and displays the active
slider percentage alongside the corresponding MCU hardware level (0-3).
"""

import glob
import os
import sys
import time

def find_brightness_file():
    files = glob.glob("/sys/class/leds/*:rgb:joystick_rings/brightness")
    if not files:
        files = glob.glob("/sys/class/leds/*rgb*/brightness")
    return files[0] if files else None

def hw_level(b):
    if b == 0:
        return "0 (Off)"
    elif b <= 20:
        return "1 (Low)"
    elif b <= 55:
        return "2 (Medium)"
    else:
        return "3 (High)"

def main():
    bf = find_brightness_file()
    if not bf:
        sys.exit("Error: No joystick_rings brightness sysfs attribute found.")

    print(f"Monitoring {bf} in real-time...")
    print("Move the brightness slider in SteamOS! Press Ctrl+C to exit.\n")

    last_val = None
    try:
        while True:
            try:
                with open(bf, "r") as f:
                    val = int(f.read().strip())
                if val != last_val:
                    print(f"  Slider: {val:3d}%  -->  Hardware Level: {hw_level(val)}")
                    last_val = val
            except (IOError, ValueError):
                pass
            time.sleep(0.05)
    except KeyboardInterrupt:
        print("\nExiting monitor.")

if __name__ == "__main__":
    main()
