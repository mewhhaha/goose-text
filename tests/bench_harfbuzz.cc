// The work of src/bench.goose, done by HarfBuzz.
//   bench_harfbuzz FONT TEXT|- MILLISECONDS [wght=N]
#include <hb.h>
#include <hb-ot.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <vector>

static double now() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec*1e9+t.tv_nsec;
}

static uint64_t checksum = 1469598103934665603ull;
static void mix(uint32_t v) { checksum = (checksum^v)*1099511628211ull; }

// As HarfBuzz's own perf/benchmark-shape.cc goes over a text.
static size_t shape(hb_buffer_t *b, hb_font_t *f, const char *text, unsigned size, bool sum) {
    size_t glyphs = 0;
    while (const char *end = (const char *) memchr(text, '\n', size)) {
        hb_buffer_clear_contents(b);
        hb_buffer_add_utf8(b, text, size, 0, end-text);
        hb_buffer_guess_segment_properties(b);
        hb_shape(f, b, nullptr, 0);
        glyphs += hb_buffer_get_length(b);
        if (sum) {
            unsigned n;
            auto *i = hb_buffer_get_glyph_infos(b, &n);
            auto *p = hb_buffer_get_glyph_positions(b, &n);
            for (unsigned k = 0; k < n; k++) {
                mix(i[k].codepoint); mix(i[k].cluster);
                mix(p[k].x_advance); mix(p[k].x_offset); mix(p[k].y_offset);
            }
        }
        size -= end+1-text;
        text = end+1;
    }
    return glyphs;
}

struct Segment { float kind, x1, y1, x2, y2, x, y; };
static std::vector<Segment> path;

static hb_draw_funcs_t *pen() {
    auto *d = hb_draw_funcs_create();
    hb_draw_funcs_set_move_to_func(d, [](hb_draw_funcs_t *, void *, hb_draw_state_t *, float x, float y, void *) {
        path.push_back({0, 0, 0, 0, 0, x, y}); }, nullptr, nullptr);
    hb_draw_funcs_set_line_to_func(d, [](hb_draw_funcs_t *, void *, hb_draw_state_t *, float x, float y, void *) {
        path.push_back({1, 0, 0, 0, 0, x, y}); }, nullptr, nullptr);
    hb_draw_funcs_set_quadratic_to_func(d, [](hb_draw_funcs_t *, void *, hb_draw_state_t *, float a, float b, float x, float y, void *) {
        path.push_back({2, a, b, 0, 0, x, y}); }, nullptr, nullptr);
    hb_draw_funcs_set_cubic_to_func(d, [](hb_draw_funcs_t *, void *, hb_draw_state_t *, float a, float b, float c, float e, float x, float y, void *) {
        path.push_back({3, a, b, c, e, x, y}); }, nullptr, nullptr);
    hb_draw_funcs_set_close_path_func(d, [](hb_draw_funcs_t *, void *, hb_draw_state_t *, void *) {
        path.push_back({4, 0, 0, 0, 0, 0, 0}); }, nullptr, nullptr);
    return d;
}

int main(int count, char **args) {
    if (count < 4) return 2;
    hb_blob_t *file = hb_blob_create_from_file_or_fail(args[1]);
    double limit = atof(args[3])*1e6;
    hb_blob_t *words = strcmp(args[2], "-") ? hb_blob_create_from_file_or_fail(args[2]) : nullptr;
    unsigned size = 0;
    const char *text = words ? hb_blob_get_data(words, &size) : nullptr;

    double begin = now();
    hb_face_t *face = hb_face_create(file, 0);
    hb_font_t *font = hb_font_create(face);
    if (count > 4) {
        hb_variation_t v;
        hb_variation_from_string(args[4], -1, &v);
        hb_font_set_variations(font, &v, 1);
    }
    if (text) {
        hb_buffer_t *b = hb_buffer_create();
        size_t glyphs = shape(b, font, text, size, false);
        double first = now()-begin;
        shape(b, font, text, size, true);
        double best = 1e30, start = now();
        for (int n = 0; n < 3 || now()-start < limit; n++) {
            double from = now();
            shape(b, font, text, size, false);
            double took = now()-from;
            if (took < best) best = took;
        }
        size_t chars = 0;
        for (unsigned i = 0; i < size; i++) chars += (text[i]&0xC0) != 0x80 && text[i] != '\n';
        printf("%zu %zu %llu %.0f %.0f\n", chars, glyphs, (unsigned long long) checksum, first, best);
        return 0;
    }
    auto *d = pen();
    unsigned glyphs = hb_face_get_glyph_count(face);
    long sum = 0;
    for (int op = 0; op < 3; op++) {
        unsigned n = op == 0 ? 0x3000 : glyphs < 3000 ? glyphs : 3000;
        double best = 1e30, start = now();
        while (now()-start < limit) {
            double from = now();
            for (unsigned i = 0; i < n; i++) {
                hb_codepoint_t g = 0;
                if (op == 0) { hb_font_get_nominal_glyph(font, i, &g); sum += g; }
                else if (op == 1) sum += hb_font_get_glyph_h_advance(font, i);
                else { path.clear(); hb_font_draw_glyph(font, i, d, nullptr); sum += path.size(); }
            }
            double took = now()-from;
            if (took < best) best = took;
        }
        printf("%.0f\n", best*10/n);
    }
    if (!sum) puts("nothing");
}
