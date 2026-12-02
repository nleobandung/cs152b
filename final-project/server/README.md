# Basys3 chat server

`chat_server.py` connects the board to a web page:

- **Board to web:** a message typed on the keypad (btnC sends it) appears on the page.
- **Web to board:** a message sent from the page scrolls across the seven-segment display, as `name: text`.

The board opens a TCP connection to the server and keeps it open. If the connection drops, the board reconnects every 3 s. The web page runs on port **8080**. The server uses only the Python standard library, so there is nothing to install.

The board's server address and port are `SERVER_IP` and `SERVER_PORT` in [`rtl/net_top.v`](../rtl/net_top.v). They are currently set to the cloud VM, `34.172.7.53`, on port **443**.

The board uses port 443 because the campus Wi-Fi blocks outgoing connections on uncommon ports like 5023, while 443 (HTTPS) is open almost everywhere. Nothing is actually encrypted; only the port number matters to the network.

## 1. Run it locally (server on the Mac)

Build the board with `SERVER_IP = 32'h0A00_0001` (10.0.0.1, the Mac's end of the SLIP link) and `SERVER_PORT = 16'd5023`. Then:

```
sudo python3 tools/slip_tun_bridge.py --demo     # terminal 1
python3 server/chat_server.py                    # terminal 2 (allow incoming connections if macOS asks)
open http://localhost:8080                       # the chat page
```

Within 3 s the board connects. The page shows "board online", and `online` scrolls across the display.

If the server isn't running, the board's connection attempt is refused every 3 s. The `--demo` ladder shows this as a SYN followed by a RST, and it is expected.

## 2. Run it on a cloud VM (the current setup)

1. Create a small Ubuntu VM. In GCP, make its external IP static: **VPC network → IP addresses → Promote to static**.
2. Allow inbound TCP **443** and **8080**. In GCP, use Cloud Shell:
   ```
   gcloud compute firewall-rules create basys3-chat --network=default \
     --direction=INGRESS --action=allow --rules=tcp:443,tcp:8080 --source-ranges=0.0.0.0/0
   ```
3. Copy `chat_server.py` to the VM and start it with the board port on 443. Ports below 1024 need root:
   ```
   sudo python3 chat_server.py --board-port 443
   ```
   To keep it running after you log out, see the systemd section below.
4. Optionally, check the server without the board. From the Mac, `nc VM_IP 443` should make the page show "board online".
5. Set `SERVER_IP` in [`rtl/net_top.v`](../rtl/net_top.v) to the VM's IP in hex (for example, `34.172.7.53` becomes `32'h22AC_0735`) and `SERVER_PORT` to `16'd443`. Then rebuild the bitstream and program the board.
6. On the Mac, share the internet connection with the board:
   ```
   sudo python3 tools/slip_tun_bridge.py --demo --nat
   ```
7. Share `http://VM_IP:8080` with others.

`--nat` turns on IP forwarding and adds a NAT rule for `10.0.0.2`. Pressing Ctrl-C removes both.

### systemd (optional)

Create `/etc/systemd/system/basys3-chat.service`:

```
[Unit]
Description=Basys3 chat server
After=network.target

[Service]
ExecStart=/usr/bin/python3 /home/YOUR_USER/chat_server.py --board-port 443
Restart=always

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
