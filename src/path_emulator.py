#!/usr/bin/env python3
"""A UDP network path in user space: delay, jitter, loss, reordering, a rate with a bounded queue,
address changes, outages, replay, corruption and two NATs. It never looks inside a datagram.

`Emulator` runs one in its own process. `path_emulator.py` alone checks its accuracy."""
import heapq
import json
import random
import selectors
import socket
import subprocess
import sys
import time

HOST = "127.0.0.1"
HEADERS = 28  # IPv4 and UDP headers count against the rate, as on a real link.
now = time.perf_counter


def udp_socket(port=0, remote=None):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    for option in (socket.SO_RCVBUF, socket.SO_SNDBUF):
        sock.setsockopt(socket.SOL_SOCKET, option, 4 << 20)
    sock.bind((HOST, port))
    if remote:
        sock.connect((HOST, remote))
    sock.setblocking(False)
    return sock


class Link:
    """One direction. Conditions can change while it runs."""

    def __init__(self, loop):
        self.loop, self.free_at, self.last_at = loop, 0, 0
        self.delay = self.jitter = self.loss = self.reorder = self.rate = self.queue = 0
        self.duplicate = self.corrupt = self.mtu = 0
        self.drop = False
        self.clear()

    def clear(self):
        self.packets = self.bytes = self.lost = self.overflow = self.late = 0
        self.gap = self.max_late = 0
        self.seen = now()

    def push(self, data, deliver):
        at, size = now(), len(data) + HEADERS
        if self.drop or (self.mtu and size > self.mtu) or random.random() * 100 < self.loss:
            self.lost += 1
            return
        if self.rate:
            byte_time = 8 / (self.rate * 1e6)
            if (max(self.free_at, at) - at) / byte_time + size > self.queue:
                self.overflow += 1
                return
            at = self.free_at = max(self.free_at, at) + size * byte_time
        at += (self.delay + random.random() * self.jitter) / 1e3
        if random.random() * 100 < self.reorder:
            at += 0.01  # Later packets overtake this one.
        else:
            at = self.last_at = max(at, self.last_at)
        if random.random() * 100 < self.corrupt:
            bad = bytearray(data)
            bad[random.randrange(len(bad))] ^= 1 << random.randrange(8)
            data = bytes(bad)
        self.loop.at(at, self, data, deliver)
        if random.random() * 100 < self.duplicate:
            self.loop.at(at + 0.005, self, data, deliver)

    def delivered(self, due, data):
        at = now()
        self.packets += 1
        self.bytes += len(data) + HEADERS
        self.gap, self.seen = max(self.gap, at - self.seen), at
        self.late += at - due > 0.005
        self.max_late = max(self.max_late, at - due)

    def stats(self):
        gap = max(self.gap, now() - self.seen)
        return {k: getattr(self, k) for k in ("packets", "bytes", "lost", "overflow", "late", "max_late")} | {"gap": gap}


class Loop:
    def __init__(self):
        self.poll, self.heap, self.serial = selectors.DefaultSelector(), [], 0

    def at(self, due, link, data, deliver):
        self.serial += 1
        heapq.heappush(self.heap, (due, self.serial, link, data, deliver))

    def listen(self, sock, handler):
        self.poll.register(sock, selectors.EVENT_READ, handler)

    def close(self, sock):
        self.poll.unregister(sock)
        sock.close()

    def run(self):
        heap = self.heap
        while True:
            while heap and heap[0][0] <= now():
                due, _, link, data, deliver = heapq.heappop(heap)
                deliver(data)
                link.delivered(due, data)
            # Short sleeps, because macOS oversleeps in proportion to the timeout.
            wait = min(0.001, max(0, heap[0][0] - now())) if heap else 0.05
            for key, _ in self.poll.select(wait):
                if not isinstance(key.fileobj, socket.socket):
                    key.data()
                    continue
                for _ in range(16):
                    try:
                        data, remote = key.fileobj.recvfrom(65535)
                    except ConnectionRefusedError:  # The far process is gone. A path would stay silent.
                        continue
                    except OSError:
                        break
                    key.data(remote[1], data)


class Port:
    """An address that talks to many remotes through one connected socket each. Sending on an
    unconnected socket costs up to 40 times more on a Mac with a network filter installed."""

    def __init__(self, loop, handler):
        self.loop, self.handler, self.remotes = loop, handler, {}
        self.listener = udp_socket()
        self.number = self.listener.getsockname()[1]
        loop.listen(self.listener, handler)

    def send(self, remote, data):
        if remote not in self.remotes:
            self.remotes[remote] = udp_socket(self.number, remote)
            self.loop.listen(self.remotes[remote], self.handler)
        send(self.remotes[remote], data)


def send(sock, data):
    try:
        sock.send(data)
    except OSError:  # Refused, a full buffer or closed by an address change: the packet is lost.
        pass


class Path:
    """Clients on one side, the server on the other. The server sees one address per client."""

    def __init__(self, loop, server):
        self.loop, self.server = loop, server
        self.links = {"up": Link(loop), "down": Link(loop)}
        self.front, self.backs, self.recorded = Port(loop, self.from_client), {}, None
        self.ports = [self.front.number]

    def from_client(self, client, data):
        if client not in self.backs:
            self.open(client)
        if self.recorded is not None:
            self.recorded.append(data)
        self.links["up"].push(data, lambda data: send(self.backs[client], data))

    def open(self, client):
        def from_server(_, data):
            self.links["down"].push(data, lambda data: self.front.send(client, data))
        self.backs[client] = udp_socket(0, self.server)
        self.loop.listen(self.backs[client], from_server)

    def rebind(self):
        for client, old in list(self.backs.items()):
            self.loop.close(old)
            self.open(client)

    def record(self):
        self.recorded = []

    def replay(self):
        """Send every recorded client packet again, from each live address and from a new one."""
        stranger = udp_socket(0, self.server)
        for i, data in enumerate(self.recorded):
            for sock in [*self.backs.values(), stranger]:
                self.loop.at(now() + i * 2e-4, self.links["up"], data, lambda data, sock=sock: send(sock, data))
        self.recorded = None


class Nats:
    """Two port-restricted NATs with a coordinator in public. `symmetric` maps every destination
    to a new public port. ports = [coordinator as seen by a, coordinator as seen by b]."""

    def __init__(self, loop, coordinator, symmetric=False):
        self.loop, self.coordinator, self.symmetric = loop, coordinator, symmetric
        self.links = {"up": Link(loop), "down": Link(loop)}  # a to b, b to a
        self.mapped, self.public, self.side = {}, {}, {}
        self.blocked = self.direct = 0
        self.inside = [Port(loop, lambda remote, data, side=side: self.outbound(side, remote, self.coordinator, data))
                       for side in (0, 1)]
        self.ports = [port.number for port in self.inside]

    def punch(self):
        """From now on every destination sees one public port, so that a hole can be punched."""
        self.symmetric = False

    def block(self):
        """The routers start over, and a hole can no longer be punched."""
        self.symmetric = True
        self.mapped.clear()
        for port in self.public.values():
            port.allowed.clear()

    def outbound(self, side, private, destination, data):
        self.side[private] = side
        key = private, destination if self.symmetric else None
        if key not in self.mapped:
            port = Port(self.loop, lambda remote, data: self.arrived(port, remote, data))
            port.private, port.side, port.allowed = private, side, set()
            self.mapped[key] = self.public[port.number] = port
        source = self.mapped[key]
        source.allowed.add(destination)
        if destination == self.coordinator:
            source.send(destination, data)
            return
        target = self.public[destination]

        def deliver(data):
            if source.number in target.allowed:
                self.direct += 1
                source.send(target.private, data)
            else:
                self.blocked += 1
        self.links["down" if side else "up"].push(data, deliver)

    def arrived(self, port, remote, data):
        if remote == self.coordinator:
            self.inside[port.side].send(port.private, data)
        elif remote not in self.public:  # A private peer addressing this public port.
            self.outbound(self.side.get(remote, 1 - port.side), remote, port.number, data)


def child(mode, target, *options):
    loop = Loop()
    model = (Path if mode == "path" else Nats)(loop, int(target), *map(bool, options))
    print(json.dumps(model.ports), flush=True)

    def command():
        line = sys.stdin.readline()
        if not line:
            sys.exit()
        name, values = json.loads(line)
        reply = None
        if name == "set":
            for way in values.pop("ways"):
                vars(model.links[way]).update(values)
        elif name == "stats":
            reply = {way: link.stats() for way, link in model.links.items()}
            reply |= {k: getattr(model, k, 0) for k in ("direct", "blocked")}
            for link in model.links.values():
                link.clear()
        else:
            getattr(model, name)()
        print(json.dumps(reply), flush=True)
    loop.poll.register(sys.stdin, selectors.EVENT_READ, command)
    loop.run()


class Emulator:
    """rate in Mbit/s, delay and jitter in ms one way, loss, reorder, duplicate and corrupt in
    percent, queue in bytes (default: one bandwidth-delay product, at least 32 KiB)."""

    def __init__(self, target, mode="path", options=(), **conditions):
        self.process = subprocess.Popen([sys.executable, "-B", __file__, mode, str(target), *map(str, options)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.ports = json.loads(self.process.stdout.readline())
        self.port = self.ports[0]
        self.worst_late = self.late = self.packets = 0
        self.set(**conditions)

    def call(self, command, **values):
        self.process.stdin.write(json.dumps([command, values]) + "\n")
        self.process.stdin.flush()
        return json.loads(self.process.stdout.readline())

    def set(self, ways=("up", "down"), **values):
        if values.get("rate") and "queue" not in values:
            values["queue"] = max(32 << 10, values["rate"] * 1e6 / 8 * 2 * values.get("delay", 0) / 1e3)
        self.call("set", ways=ways, **values)

    def stats(self):
        result = self.call("stats")
        for way in ("up", "down"):
            self.late += result[way]["late"]
            self.packets += result[way]["packets"]
            self.worst_late = max(self.worst_late, result[way]["max_late"])
        return result

    def __getattr__(self, name):  # rebind, record, replay
        return lambda: self.call(name)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        self.process.wait()
        self.process.stdout.close()


def blast(port, rate, seconds):
    """Send numbered 1,200-byte datagrams at a constant rate, headers included."""
    sock, start, sent = udp_socket(0, int(port)), now(), 0
    pause = (1200 + HEADERS) * 8 / (float(rate) * 1e6)
    while (elapsed := now() - start) < float(seconds):
        while sent * pause <= elapsed:
            sock.send(b"%-32.9f" % now() + sent.to_bytes(8, "big") + bytes(1160))
            sent += 1
        time.sleep(0.0002)
    print(sent)


def measure(offered, seconds=1.5, **conditions):
    """Offer a constant load. Returns received Mbit/s, received share, median and p99 delay in ms,
    and the share that arrived out of order."""
    sink = udp_socket()
    sink.settimeout(0.6)
    with Emulator(sink.getsockname()[1], **conditions) as path, \
            subprocess.Popen([sys.executable, "-B", __file__, "blast", str(path.port), str(offered), str(seconds)],
                             stdout=subprocess.PIPE) as sender:
        times, delays, late, highest = [], [], 0, -1
        try:
            while True:
                data = sink.recv(2048)
                times.append(now())
                delays.append((times[-1] - float(data[:32])) * 1e3)
                number = int.from_bytes(data[32:40], "big")
                late += number < highest
                highest = max(highest, number)
        except TimeoutError:
            pass
        sent = int(sender.stdout.read())
    sink.close()
    delays.sort()
    count = len(times)
    return ((count - 1) * (1200 + HEADERS) * 8 / (times[-1] - times[0]) / 1e6, count / sent,
            delays[count // 2], delays[count * 99 // 100], late / count)


def check():
    """The accuracy of each condition, as (name, measured, passed)."""
    rate, share, median, p99, _ = measure(200)
    yield "no conditions, 200 Mbit/s", f"{share:.2%} delivered, median {median:.2f} ms, p99 {p99:.1f} ms", \
        share > 0.999 and median < 1
    for delay in (20, 60):
        _, share, median, p99, _ = measure(50, delay=delay)
        yield f"delay {delay} ms", f"median {median:.2f} ms, p99 {p99:.1f} ms", share == 1 and delay <= median < delay + 1
    for limit in (20, 100):
        rate, _, median, _, _ = measure(limit * 1.5, rate=limit, delay=20)
        queue = 40  # Offered above the rate, the queue of one round trip stays full.
        yield f"rate {limit} Mbit/s, queue {queue} ms", f"{rate:.1f} Mbit/s, median {median:.1f} ms", \
            abs(rate / limit - 1) < 0.02 and abs(median - 20 - queue) < 5
    _, share, _, _, _ = measure(100, loss=2)
    yield "loss 2%", f"{1 - share:.2%}", 0.015 < 1 - share < 0.025
    _, share, median, _, late = measure(50, delay=20, jitter=10, reorder=3)
    yield "jitter 10 ms, reorder 3%", f"median {median:.1f} ms, {late:.1%} out of order", \
        share == 1 and 24 < median < 32 and 0.015 < late < 0.045


if __name__ == "__main__":
    if sys.argv[1:2] == ["blast"]:
        blast(*sys.argv[2:])
    elif len(sys.argv) > 1:
        child(*sys.argv[1:])
    else:
        failed = False
        for name, value, passed in check():
            print(f"{'ok  ' if passed else 'FAIL'} {name:30s} {value}", flush=True)
            failed |= not passed
        sys.exit(failed)
