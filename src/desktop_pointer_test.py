#!/usr/bin/env python3
"""The remote pointer without any screen: when desktop_pointer.c borrows the owner's pointer, and its
picture. Set ECO_POINTER_SHOTS to a folder to keep the picture."""
import ctypes as C
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import zlib

ROOT = Path(__file__).resolve().parent.parent
TAKE, MOVE, DOWN, UP, SCROLL, BACK = range(1, 7)
OWNER, OWN_WINDOW = 1, 2
LEFT, RIGHT = 0, 1


class Step(C.Structure):
    _fields_ = [("kind", C.c_int), ("button", C.c_int), ("count", C.c_int), ("x", C.c_double), ("y", C.c_double)]


class Pointer(C.Structure):
    _fields_ = [("x", C.c_double), ("y", C.c_double)] + \
        [(name, C.c_int) for name in ("placed", "direct", "taken", "held", "dropped", "pressed", "clicks", "button")] + \
        [("press_x", C.c_double), ("press_y", C.c_double), ("since", C.c_longlong), ("back_at", C.c_longlong),
         ("last_button", C.c_int), ("count", C.c_int), ("last_x", C.c_double), ("last_y", C.c_double),
         ("last", C.c_longlong)]


class Remote:
    """A pointer with a clock, and what it did to the real one."""

    def __init__(self, library, direct=False):
        self.library, self.p, self.out = library, Pointer(direct=direct), (Step * 16)()
        self.now, self.seen = 1000, 0

    def call(self, name, *args):
        count = getattr(self.library, "eco_pointer_" + name)(C.byref(self.p), *args, self.seen,
                                                             C.c_longlong(self.now), self.out)
        assert 0 <= count <= 16
        return self.steps(count)

    def steps(self, count):
        result = []
        for s in self.out[:count]:
            result.append({TAKE: (TAKE,), BACK: (BACK,), DOWN: (DOWN, s.button, s.count), UP: (UP, s.button, s.count)}
                          .get(s.kind, (s.kind, s.x, s.y)))
        return result

    def move(self, x, y): return self.call("move", C.c_double(x), C.c_double(y))
    def down(self, button=LEFT): return self.call("button", button, 1)
    def up(self, button=LEFT): return self.call("button", button, 0)
    def scroll(self, dx, dy): return self.call("scroll", dx, dy)
    def commit(self): return self.call("commit")
    def release(self): return self.steps(self.library.eco_pointer_release(C.byref(self.p), self.out))
    def wait(self): return self.library.eco_pointer_wait(C.byref(self.p), C.c_longlong(self.now))

    def tick(self, ms=0):
        self.now += ms
        return self.call("tick")


def clicks(library):
    r = Remote(library)
    assert r.move(100, 50) == [] and r.wait() == -1, "moving must not touch the owner's pointer"
    assert r.down() == [] and 0 < r.wait() <= 250
    r.now += 80
    assert r.up() == [(TAKE,), (MOVE, 100, 50), (DOWN, LEFT, 1), (UP, LEFT, 1)]
    assert r.tick(20) == [] and r.wait() == 20 and r.tick(20) == [(BACK,)] and r.wait() == -1
    # The second click of a double click borrows again, or is still borrowed.
    r.now += 60
    r.move(102, 50)
    r.down()
    assert r.up() == [(TAKE,), (MOVE, 102, 50), (DOWN, LEFT, 2), (UP, LEFT, 2)]
    r.down()
    assert r.up() == [(MOVE, 102, 50), (DOWN, LEFT, 3), (UP, LEFT, 3)]
    r.now += 501
    r.down()
    assert (DOWN, LEFT, 1) in r.up(), "too late for a double click"
    r.down(RIGHT)
    assert (DOWN, RIGHT, 1) in r.up(RIGHT), "another button starts again"


def drags(library):
    r = Remote(library)
    r.move(10, 10)
    r.down()
    assert r.move(13, 10) == [], "a hand trembles"
    assert r.move(20, 12) == [(TAKE,), (MOVE, 10, 10), (DOWN, LEFT, 1), (MOVE, 20, 12)]
    assert r.move(30, 12) == [(MOVE, 30, 12)] and r.wait() == -1
    assert r.scroll(0, 1) == [(SCROLL, 0, 1)]
    assert r.up() == [(UP, LEFT, 1)] and r.tick(40) == [(BACK,)]
    # A long press, then a key while a button is about to go down.
    r.now += 1000
    r.down()
    assert r.tick(249) == [] and r.tick(1) == [(TAKE,), (MOVE, 30, 12), (DOWN, LEFT, 1)]
    r.up()
    r.tick(40)
    r.now += 1000
    r.down()
    assert r.commit()[-1] == (DOWN, LEFT, 1) and r.release() == [(UP, LEFT, 1), (BACK,)] and r.wait() == -1
    # A second button while the first is held back.
    r.now += 1000
    r.down()
    assert r.down(RIGHT)[-2:] == [(DOWN, LEFT, 1), (DOWN, RIGHT, 1)]
    assert r.up() == [(UP, LEFT, 1)] and r.tick(100) == [], "one button is still down"
    assert r.up(RIGHT) == [(UP, RIGHT, 1)] and r.tick(40) == [(BACK,)]


def scrolls(library):
    r = Remote(library)
    r.move(5, 6)
    assert r.scroll(0, 3) == [(TAKE,), (MOVE, 5, 6), (SCROLL, 0, 3)]
    r.now += 30
    assert r.scroll(1, 0) == [(MOVE, 5, 6), (SCROLL, 1, 0)] and r.tick(39) == [] and r.tick(1) == [(BACK,)]


def owner(library):
    """Never click while the owner holds a button."""
    r = Remote(library)
    r.move(50, 50)
    r.seen = OWNER
    assert r.scroll(0, 1) == []
    r.down()
    assert r.up() == [] and r.tick(100) == [] and 0 < r.wait() <= 15
    r.down()
    assert r.up() == [], "a double click waits whole"
    r.seen = 0
    assert r.tick() == [(TAKE,), (MOVE, 50, 50), (DOWN, LEFT, 1), (UP, LEFT, 1), (DOWN, LEFT, 2), (UP, LEFT, 2)]
    r.tick(40)
    r.seen = OWNER
    r.now += 1000
    r.down()
    assert r.move(90, 90) == [] and r.tick(500) == [] and r.wait() == -1
    r.seen = 0
    assert r.move(95, 95) == [] and r.up() == [] and r.tick(100) == [], "a dropped press has no release"
    r.down()
    assert r.up()[-1][0] == UP, "the next one works"


def own_window(library):
    for direct in (False, True):
        r = Remote(library, direct)
        r.move(50, 50)
        r.seen = OWN_WINDOW
        assert r.down() == [] and r.up() == [] and r.scroll(0, 1) == [] and r.wait() == -1
        r.seen = 0
        r.down()
        r.seen = OWN_WINDOW
        assert direct or r.up() == [] and r.wait() == -1, "a window that opened under a waiting click"


def over(library):
    """What waits when the session ends never happens, and nothing stays borrowed."""
    r = Remote(library)
    r.move(50, 50)
    r.seen = OWNER
    r.down()
    r.up()
    r.down()
    library.eco_pointer_cancel(C.byref(r.p))
    r.seen = 0
    assert r.up() == [] and r.tick(300) == [] and r.wait() == -1
    r.down()
    r.up()
    r.down()
    library.eco_pointer_cancel(C.byref(r.p))
    assert r.up() == [] and r.tick(40) == [(BACK,)] and r.wait() == -1


def direct(library):
    r = Remote(library, True)
    assert r.move(1, 2) == [(MOVE, 1, 2)] and r.down() == [(DOWN, LEFT, 1)] and r.move(3, 4) == [(MOVE, 3, 4)]
    assert r.up() == [(UP, LEFT, 1)] and r.scroll(0, 1) == [(SCROLL, 0, 1)] and r.wait() == -1
    r.down()
    assert r.release() == [(UP, LEFT, 2)]


def noise(library):
    """Whatever happens, presses and releases pair up and the owner's pointer comes back."""
    rng = random.Random(7)
    for _ in range(400):
        r = Remote(library)
        held, taken = set(), False

        def check(steps, seen):
            nonlocal taken
            for step in steps:
                if step[0] == TAKE:
                    assert not taken and not seen, "borrowed at the wrong time"
                    taken = True
                elif step[0] == BACK:
                    assert taken and not held
                    taken = False
                elif step[0] == DOWN:
                    assert taken and step[1] not in held
                    held.add(step[1])
                elif step[0] == UP:
                    held.remove(step[1])
                else:
                    assert taken
        for _ in range(80):
            r.now += rng.choice((0, 5, 20, 60, 300))
            # The platform cannot tell the owner's buttons from its own, so it reports neither then.
            r.seen = 0 if held else rng.choice((0, 0, 0, OWNER, OWN_WINDOW))
            action = rng.randrange(7)
            if action == 0: steps = r.move(rng.randrange(20), rng.randrange(20))
            elif action in (1, 2): steps = r.down(rng.randrange(3))
            elif action in (3, 4): steps = r.up(rng.randrange(3))
            elif action == 5: steps = r.scroll(0, 1)
            else: steps = r.tick()
            check(steps, r.seen)
        check(r.release(), 0)
        assert not held and not taken and r.wait() == -1


def picture(library):
    size = 1200 * 200
    pixels, w, h = (C.c_uint32 * size)(), C.c_int(), C.c_int()

    def draw(name, arrow, scale, room=size):
        return library.eco_pointer_draw(name, arrow, C.c_double(scale), pixels, room, C.byref(w), C.byref(h))
    assert draw(b"", 0, 1) == 0 and draw(b"studio", 1, 1, 100) == 0
    for scale in (1, 1.5, 2, 4):
        assert draw(b"x" * 64, 1, scale) == 1, "the longest name must fit"
    sizes = []
    for scale in (1, 2):
        assert draw(b"", 1, scale) == 1
        at = [pixels[y * w.value + x] for y, x in ((int(6 * scale), int(6 * scale)), (h.value - 1, w.value - 1))]
        assert at == [0xFF7CEBC6, 0], [hex(a) for a in at]
        assert draw(b"studio", 1, scale) == 1
        sizes.append((w.value, h.value))
        inside = pixels[: w.value * h.value]
        assert 0xFF0B1415 in inside or scale == 1, "no text; is a font missing?"
        # Premultiplied: no channel above its alpha.
        assert all(max(p >> 16 & 255, p >> 8 & 255, p & 255) <= p >> 24 for p in inside)
        if folder := os.environ.get("ECO_POINTER_SHOTS"):
            save(Path(folder) / f"pointer-{scale}x.png", w.value, h.value, inside)
    assert abs(sizes[1][0] - 2 * sizes[0][0]) <= 3 and abs(sizes[1][1] - 2 * sizes[0][1]) <= 2, sizes


def save(path, width, height, pixels):
    """RGBA PNG; the edges come back from premultiplied."""
    rows = b""
    for y in range(height):
        rows += b"\0"
        for p in pixels[y * width:(y + 1) * width]:
            a = p >> 24
            rows += bytes(min(255, (p >> s & 255) * 255 // a) if a else 0 for s in (16, 8, 0)) + bytes([a])

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) +
                     chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def main():
    subprocess.run([ROOT / "src" / "build.sh", "desktop-deps"], check=True)
    with TemporaryDirectory() as directory:
        path = Path(directory) / "pointer.so"
        subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC",
                        "-isystem", ROOT / ".eco-deps" / "stb", ROOT / "src" / "desktop_pointer.c", "-o", path, "-lm"],
                       check=True)
        library = C.CDLL(str(path))
        for check in (clicks, drags, scrolls, owner, own_window, over, direct, noise, picture):
            check(library)
    print("Remote pointer: clicks, drags, long presses, scrolling, a busy owner, Eco's windows and the picture passed")


if __name__ == "__main__":
    sys.exit(main())
