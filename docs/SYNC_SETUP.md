# Pair an iPhone with Crow on Linux

In the source checkout run `python3 desktop/wifi/setup.py` to display the pairing code. Keep it private. Start the service with `python3 desktop/wifi/server.py` and leave it running while syncing. The service uses TCP port 48319. Both devices need to reach the PC on the same Wi-Fi network.

In desktop Settings choose **Test connection**. On iPhone open **Save sync**, paste the pairing code and tap **Test connection**. Enable the game on each device. Close the world before syncing, then use **Sync now** on the sending device followed by the receiving device. Confirm any first-sync preview and resolve any conflict shown.

The PC holds snapshots under `$XDG_DATA_HOME/crow/wifi/objects` (default `~/.local/share/crow/wifi/objects`). Pairing pins the PC certificate and stores its bearer token in the iPhone Keychain. Rerun setup to display the current address if Wi-Fi changes.
