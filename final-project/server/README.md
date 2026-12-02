# Basys3 chat server

`chat_server.py` connects the board to a web page:

- **Board to web:** a message typed on the keypad (btnC sends it) appears on the page.
- **Web to board:** a message sent from the page scrolls across the seven-segment display, as `name: text`.

The board opens a TCP connection to the server on port **5023** and keeps it open. If the connection drops, the board reconnects every 3 s. The web page runs on port **8080**. The server uses only the Python standard library, so there is nothing to install.

## 1. Test locally first (server on the Mac)

The board's default server address is `10.0.0.1`, which is the Mac's end of the SLIP link.

```
sudo python3 tools/slip_tun_bridge.py --demo     # terminal 1
python3 server/chat_server.py                    # terminal 2 (allow incoming connections if macOS asks)
open http://localhost:8080                       # the chat page
```

Within 3 s the board connects. The page shows "board online", and `online` scrolls across the display.

If the server isn't running, the board's connection attempt is refused every 3 s. The `--demo` ladder shows this as a SYN followed by a RST, and it is expected.

## 2. Run it on a cloud VM

1. Create a small Ubuntu VM with a static public IP.
2. In the provider's firewall, allow inbound TCP **5023** and **8080**. If `ufw` is enabled on the VM, also run `sudo ufw allow 5023,8080/tcp`.
3. Copy the server to the VM and start it:
   ```
   scp server/chat_server.py ubuntu@VM_IP:
   ssh ubuntu@VM_IP 'python3 chat_server.py'
   ```
   To keep the server running after you log out, see the systemd section below.
4. Set the board's server address to the VM's IP in [`rtl/net_top.v`](../rtl/net_top.v), using `SERVER_IP`. For example, `34.120.5.6` becomes `32'h2278_0506`. Then rebuild the bitstream and program the board.
5. On the Mac, share the internet connection with the board:
   ```
   sudo python3 tools/slip_tun_bridge.py --demo --nat
   ```
6. Share `http://VM_IP:8080` with others.

`--nat` turns on IP forwarding and adds a NAT rule for `10.0.0.2`. Pressing Ctrl-C removes both.

### systemd (optional)

Create `/etc/systemd/system/basys3-chat.service`:

```
[Unit]
Description=Basys3 chat server
After=network.target

[Service]
ExecStart=/usr/bin/python3 /home/ubuntu/chat_server.py
Restart=always
User=ubuntu

[Install]
WantedBy=multi-user.target
```

Then start it:

```
sudo systemctl daemon-reload && sudo systemctl enable --now basys3-chat
journalctl -u basys3-chat -f        # the chat log
```

## Line format (board ↔ server)

Plain ASCII lines ending in `\n`.

- The board keeps the first 32 characters of each line. The server trims what it sends to that length.
- The display can't draw K, M, V, W or X. They show as dashes.
- When the board connects, the server sends `online`.
- If the board resets, its next connection replaces the old one.

## Notes

- **Server restart:** if you restart the server while the board is connected, the board doesn't find out until it next sends something. Press btnU to reset the board, or send a message from the keypad. Either way the board reconnects within a few seconds.
- **Port 23 console:** don't use `nc 10.0.0.2 23` while the chat is running. The board has one connection slot, so the console would take over the chat connection.
