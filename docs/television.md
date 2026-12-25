# Even the television is maintained

The smallest project here, and a good example of the method. A slow Android TV looks like a closed box you can do nothing about.
You can: look at what it is doing.

One timer on the server looks at the TV every five minutes, over ADB. Most of the time it finds nothing to do and ends in silence.

| Job | When |
|---|---|
| Prepare apps that were updated | when the TV is on and nothing is playing |
| Restore a performance setting that the TV sometimes erases when it starts | when it is missing |
| Close apps left in the background | after 10 minutes |
| Restart | after 7 days without one, and only when nobody is watching |

**Prepared apps.** After an update, Android translates an app little by little while you use it. The server asks for that translation in
advance, and only for the apps that changed: [`precompile-apps.sh`](../extras/tv-precompile/precompile-apps.sh).

**Off is not broken.** The TV is off most of the time. If it does not answer, the scripts end without an error and without an alert.

**A schedule that never met the TV.** The first version had three timers: one prepared apps four times a day, one restarted the TV on Monday at 04:30.
At those hours the TV had usually left the network, so most runs did nothing, politely. Now the *state* decides, not the clock: "on, and idle"
instead of "04:30".

**The screen that went black** in the middle of a video: another player, paused in the background, was holding the TV's only video decoder.
*Paused does not mean stopped.* That player is now closed a few seconds after you leave it.

The TV accepts only this server, only from inside the house, and only after a confirmation on its screen.
