#ifndef ECO_DESKTOP_POINTER_H
#define ECO_DESKTOP_POINTER_H

// The pointer of whoever controls this computer. The platform reports what the remote side does and
// runs the steps it gets back, all at once and in order. Coordinates are those of the input space.
enum {
    ECO_POINTER_TAKE = 1,   // remember where the owner's pointer is
    ECO_POINTER_MOVE,       // to x, y
    ECO_POINTER_DOWN,       // a button, for the click of that count
    ECO_POINTER_UP,
    ECO_POINTER_SCROLL,     // x notches right, y down
    ECO_POINTER_GIVE_BACK   // put the owner's pointer back
};
// What the platform sees at eco_pointer_target when it calls.
enum { ECO_OWNER_HOLDS = 1, ECO_OWN_WINDOW = 2 };
enum { ECO_POINTER_STEPS = 16 };

typedef struct { int kind, button, count; double x, y; } EcoPointerStep;

typedef struct {
    double x, y;            // where the remote pointer is
    int placed;             // x and y are known
    int direct;             // events need no borrowing: a second real pointer, or only one to move
    int taken, held;        // the owner's pointer is borrowed; bit set of buttons really down
    int dropped;            // buttons whose press was refused, so their release is too
    // A press held back until it is a click, a drag or a long press.
    int pressed, clicks, button;
    double press_x, press_y;
    long long since, back_at;
    // The latest press, to count double and triple clicks.
    int last_button, count;
    double last_x, last_y;
    long long last;
} EcoPointer;

// Times are monotonic milliseconds. Each call returns the number of steps in out[ECO_POINTER_STEPS].
int eco_pointer_move(EcoPointer *p, double x, double y, int seen, long long now, EcoPointerStep *out);
int eco_pointer_button(EcoPointer *p, int button, int down, int seen, long long now, EcoPointerStep *out);
int eco_pointer_scroll(EcoPointer *p, int dx, int dy, int seen, long long now, EcoPointerStep *out);
int eco_pointer_tick(EcoPointer *p, int seen, long long now, EcoPointerStep *out);
// Stops waiting to see what a press becomes: a key follows, or the caller already knows.
int eco_pointer_commit(EcoPointer *p, int seen, long long now, EcoPointerStep *out);
// Drops what still waits: whoever made it may do nothing more.
void eco_pointer_cancel(EcoPointer *p);
int eco_pointer_release(EcoPointer *p, EcoPointerStep *out);
// Milliseconds until the next tick, or -1.
int eco_pointer_wait(const EcoPointer *p, long long now);
// Where the next event lands: a press held back stays where it was made.
void eco_pointer_target(const EcoPointer *p, double *x, double *y);

// Draws the arrow, or only the name when arrow is 0, as premultiplied 0xAARRGGBB. The tip is at
// ECO_POINTER_TIP*scale on both axes. Returns 0 when there is nothing to draw or no room.
enum { ECO_POINTER_TIP = 3, ECO_POINTER_PIXELS = 1200 * 200 };
int eco_pointer_draw(const char *name, int arrow, double scale, unsigned *out, int capacity,
                     int *width, int *height);

#endif
