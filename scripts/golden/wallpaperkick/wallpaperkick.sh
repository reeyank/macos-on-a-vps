#!/bin/sh
# Fresh-boot WallpaperAgent sometimes starts before the login session owns the display store and leaves
# a black desktop until restarted; killing it lets launchd relaunch it and paint the static image.
sleep 25
pkill -x WallpaperAgent
