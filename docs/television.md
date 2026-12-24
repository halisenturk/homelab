# Even the television is maintained

The smallest project here, and a good example of the method. A slow Android TV looks like a closed box you can do nothing about.
You can: look at what it is doing.

| Job | When |
|---|---|
| Prepare apps that were updated | 4 times a day |
| Light check: restore a setting that a Google sync keeps erasing | every 15 minutes |
| Restart, unless somebody is watching | Monday, 04:30 |

**Prepared apps.** After an update, Android translates an app little by little while you use it. The server asks for that translation in
advance, over ADB, and only for the apps that changed: [`precompile-apps.sh`](../extras/tv-precompile/precompile-apps.sh).

**Off is not broken.** The TV is off most of the time. If it does not answer, the scripts end without an error and without an alert.

**The screen that went black** in the middle of a video: another player, paused in the background, was holding the TV's only video decoder.
The light check now closes that player when it is not on screen. *Paused does not mean stopped.*

The TV accepts only this server, only from inside the house, and only after a confirmation on its screen. The difference can be felt, but I
never timed it, so there is no number here.
