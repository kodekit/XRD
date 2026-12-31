"""A slow network: forwards 127.0.0.1:LISTEN to 127.0.0.1:TARGET at RATE bytes per second. usage: slow.py LISTEN TARGET RATE"""
import socket, sys, threading, time

listen, target, rate = map(int, sys.argv[1:])


def pump(a, b, slow):
    try:
        while data := a.recv(4096):
            if slow:
                time.sleep(len(data) / rate)
            b.sendall(data)
    except OSError:
        pass
    a.close()
    b.close()


server = socket.create_server(("127.0.0.1", listen))
while True:
    client, _ = server.accept()
    upstream = socket.create_connection(("127.0.0.1", target))
    for s in (client, upstream):   # small buffers, so that the delay shows at once
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
    threading.Thread(target=pump, args=(client, upstream, False), daemon=True).start()
    threading.Thread(target=pump, args=(upstream, client, True), daemon=True).start()
