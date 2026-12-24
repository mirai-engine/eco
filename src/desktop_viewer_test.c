// desktop_viewer.c with hands and eyes for desktop_viewer_test.py, which builds it: lines in the file
// ECO_TEST_COMMANDS become SDL events or a picture of the window.
#include <SDL3/SDL.h>

static bool test_present(SDL_Renderer *renderer);
static float test_scale(SDL_Window *window);
#define SDL_RenderPresent test_present
#define SDL_GetWindowDisplayScale test_scale
#define eco_view_poll viewer_poll
#include "desktop_viewer.c"
#undef eco_view_poll
#undef SDL_RenderPresent
#undef SDL_GetWindowDisplayScale

static char shot[1024];
static long position;

static float test_scale(SDL_Window *window) {
    (void)window;
    const char *value = getenv("ECO_TEST_SCALE");
    return value ? (float)atof(value) : 1;
}

static bool test_present(SDL_Renderer *renderer) {
    if (*shot) {
        SDL_Surface *pixels = SDL_RenderReadPixels(renderer, NULL);
        char part[1100];
        snprintf(part, sizeof(part), "%s.part", shot);
        SDL_SaveBMP(pixels, part);
        SDL_DestroySurface(pixels);
        rename(part, shot);
        *shot = 0;
    }
    return SDL_RenderPresent(renderer);
}

// On the viewer's own thread, before it takes its events.
static void commands(Viewer *v) {
    FILE *file = fopen(getenv("ECO_TEST_COMMANDS"), "r");
    char line[1100], word[32], rest[1024];
    if (!file) return;
    fseek(file, position, SEEK_SET);
    while (fgets(line, sizeof(line), file) && strchr(line, '\n')) {
        position = ftell(file);
        float x = 0, y = 0;
        int code = 0;
        if (sscanf(line, "%31s %1023[^\n]", word, rest) < 1) continue;
        if (!strcmp(word, "shot")) { SDL_strlcpy(shot, rest, sizeof(shot)); v->dirty = 1; continue; }
        SDL_Event ev;
        SDL_zero(ev);  // {0} clears only the first member of a union
        sscanf(rest, "%f %f", &x, &y);
        sscanf(rest, "%d", &code);
        if (!strcmp(word, "quit")) ev.type = SDL_EVENT_QUIT;
        if (!strcmp(word, "blur")) ev.type = SDL_EVENT_WINDOW_FOCUS_LOST;
        if (!strcmp(word, "keydown") || !strcmp(word, "keyup")) {
            ev.type = word[3] == 'd' ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
            ev.key.down = word[3] == 'd';
            ev.key.scancode = (SDL_Scancode)code;
            ev.key.key = SDL_GetKeyFromScancode(ev.key.scancode, 0, false);
        }
        if (!strcmp(word, "move")) { ev.type = SDL_EVENT_MOUSE_MOTION; ev.motion.x = x; ev.motion.y = y; }
        if (!strcmp(word, "press") || !strcmp(word, "release")) {
            ev.type = *word == 'p' ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP;
            ev.button.button = SDL_BUTTON_LEFT;
            ev.button.down = *word == 'p';
            ev.button.x = x;
            ev.button.y = y;
        }
        if (ev.type) SDL_PushEvent(&ev);
        if (!strcmp(word, "state")) {
            // Where the buttons are, and what the window holds on to.
            char part[1100];
            snprintf(part, sizeof(part), "%s.part", rest);
            FILE *state = fopen(part, "w");
            fprintf(state, "%d %d %d %d %d %g %g %g %g\n", v->screen, SDL_GetWindowMouseGrab(v->window), SDL_GetWindowKeyboardGrab(v->window),
                    SDL_CursorVisible(), focused(v), v->retry.x, v->retry.y, v->close.x, v->close.y);
            fclose(state);
            rename(part, rest);
        }
    }
    fclose(file);
}

EXPORT int eco_view_poll(Viewer *v, Input *out, int wait) {
    commands(v);
    return viewer_poll(v, out, wait);
}
