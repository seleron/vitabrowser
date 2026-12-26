/* Host simulator of the vitaSDK surface that frontends/vita uses.
 *
 * Links under the real Vita frontend (built with VITA_HOST_SIM=YES, see
 * tools/run-vita-sim.sh) in place of libvita2d and the SceCtrl / kernel
 * stubs, so the unmodified frontend -- main loop, window, file-path table,
 * text layout, bitmaps, plotters -- runs the real patched engine on the
 * build machine:
 *
 *  - vita2d draw calls are rasterised into a 960x544 RGBA frame with the
 *    GPU's pixel-centre coverage rule and straight-alpha blending, honouring
 *    the clip rectangle;
 *  - text is the frontend's own (vita/text.c: FreeType into an alpha
 *    atlas, the same fonts as on the Vita); only the atlas draw is here;
 *  - input is scripted: once the screen has been idle for a while (the page
 *    has settled) the last shown frame is written to VITA_SIM_OUT/page-N.png
 *    and R is pressed to open the next test page; after VITA_SIM_PAGES
 *    pages, START quits. With VITA_SIM_AUTOTEST=1 it instead presses SQUARE
 *    once (the frontend's autotest, vita/main.c) and START when the
 *    autotest's ux0:data/VitaBrowser/autotest.done marker appears -- so the
 *    simulator writes the same log and plot dumps a Vita does.
 *
 *  - the C library's gaps are modelled where they have bitten: vitaSDK's
 *    newlib iconv has no converters at all, so iconv_open() fails here too
 *    (hardware run 2, doc 10). Every engine library must work without it.
 *
 * What this cannot tell you: anything about the GXM, the Vita's real
 * memory, or speed. It proves the frontend's logic, not the hardware.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <unistd.h>

#include <errno.h>
#include <iconv.h>
#include <zlib.h>

#include <vita2d.h>
#include <psp2/touch.h>
#include <psp2/ctrl.h>
#include <psp2/kernel/processmgr.h>
#include <psp2/kernel/threadmgr.h>

#define W 960
#define H 544

static uint32_t back[W * H];	/* frame being drawn, RGBA8 as vita2d packs */
static uint32_t shown[W * H];	/* last swapped frame */
static uint32_t clear_color = 0xff000000;
static unsigned int sim_failures;
static int clip_on;
static int cx0, cy0, cx1 = W, cy1 = H;
/* Unit 808: what has been taken out of the stencil's rectangle since it was
 * written (by draws that never pass, sceGxmSetFrontStencilFunc below). As in
 * libvita2d, both setting the rectangle and switching clipping on write the
 * stencil anew. */
static unsigned char cut[W * H];
static int cut_any, cutting;
static unsigned int frames, calls;
/* VitaBrowser unit 635: frames the frontend drew only for animation
 * frames (vitasim_frame_is_anim): shown, but not counted in `frames`, so
 * a page whose only activity is a looping animation still settles. */
static unsigned int anim_frames;
int vitasim_frame_is_anim(void) __attribute__((weak));

/* ---- pixels ---------------------------------------------------------- */

static void blend(int x, int y, uint32_t c, unsigned int cover)
{
	uint32_t *d;
	unsigned int a, i, out = 0xff000000u;

	if (x < 0 || y < 0 || x >= W || y >= H)
		return;
	if (cutting) {
		cut[y * W + x] = 1;
		return;
	}
	if (clip_on && cut[y * W + x])
		return;
	if (clip_on && (x < cx0 || y < cy0 || x >= cx1 || y >= cy1))
		return;
	a = ((c >> 24) * cover) / 255;
	if (a == 0)
		return;
	d = &back[y * W + x];
	if (a == 255) {
		*d = c | 0xff000000u;
		return;
	}
	for (i = 0; i < 24; i += 8) {
		unsigned int s = (c >> i) & 0xff, t = (*d >> i) & 0xff;
		out |= ((s * a + t * (255 - a)) / 255) << i;
	}
	*d = out;
}

/* Pixel (i,j) is covered when its centre (i+.5, j+.5) is inside. */
static int first_px(float v) { return (int)ceilf(v - 0.5f); }

/* ---- vita2d ---------------------------------------------------------- */

static unsigned char pool[8 << 20];
static size_t pool_used;

int vita2d_init(void) { return 0; }
/* Patch 359: the size the frontend asked for (VITA_FRAME_POOL), so
 * vita2d_pool_free_space() answers as the device's pool would. */
static size_t pool_limit = sizeof(pool);
int vita2d_init_advanced(unsigned int size)
{
	if (size > 0 && size < sizeof(pool))
		pool_limit = size;
	return 0;
}
int vita2d_fini(void) { return 0; }
void vita2d_wait_rendering_done(void) { }
void vita2d_set_vblank_wait(int e) { (void)e; }
void vita2d_set_clear_color(unsigned int c) { clear_color = c; }
static void stencil_new(void)
{
	if (cut_any)
		memset(cut, 0, sizeof(cut));
	cut_any = 0;
}
void vita2d_start_drawing(void) { pool_used = 0; stencil_new(); }
void vita2d_end_drawing(void) { }
void vita2d_clear_screen(void)
{
	int i;
	for (i = 0; i < W * H; i++)
		back[i] = clear_color;
}
void vita2d_swap_buffers(void)
{
	memcpy(shown, back, sizeof(shown));
	if (vitasim_frame_is_anim != NULL && vitasim_frame_is_anim())
		anim_frames++;	/* unit 635 */
	else
		frames++;
}
/* The front buffer: what vita_diag_screenshot() reads. */
void *vita2d_get_current_fb(void) { return shown; }
void vita2d_enable_clipping(void) { clip_on = 1; cutting = 0; stencil_new(); }
void vita2d_disable_clipping(void) { clip_on = 0; cutting = 0; }
static void pool_takes(unsigned int corners, unsigned int size);
void vita2d_set_clip_rectangle(int x0, int y0, int x1, int y1)
{
	cx0 = x0; cy0 = y0; cx1 = x1; cy1 = y1;
	cutting = 0;
	pool_takes(4, 16);
	pool_takes(4, 16);
	stencil_new();
}
SceGxmContext *vita2d_get_context(void) { return NULL; }
void sceGxmSetFrontStencilFunc(SceGxmContext *context, SceGxmStencilFunc func,
		SceGxmStencilOp stencilFail, SceGxmStencilOp depthFail,
		SceGxmStencilOp depthPass, unsigned char compareMask,
		unsigned char writeMask)
{
	(void)context; (void)depthFail; (void)compareMask; (void)writeMask;
	cutting = 0;
	if (func == SCE_GXM_STENCIL_FUNC_NEVER &&
	    stencilFail == SCE_GXM_STENCIL_OP_ZERO) {
		cutting = cut_any = 1;
	} else if (func == SCE_GXM_STENCIL_FUNC_EQUAL &&
		   depthPass == SCE_GXM_STENCIL_OP_KEEP) {
		clip_on = 1;
	} else {
		fprintf(stderr, "vitasim: a stencil test that is not modelled\n");
		exit(6);
	}
}
void *vita2d_pool_memalign(unsigned int size, unsigned int align)
{
	size_t at = (pool_used + align - 1) / align * align;
	if (at + size > pool_limit)
		return NULL;	/* as vita2d; the caller looks */
	pool_used = at + size;
	return pool + at;
}
/* What vita2d's own drawing functions take from it, corners and their
 * numbers. They do not look: on the Vita this is a write to address 0. */
static void pool_takes(unsigned int corners, unsigned int size)
{
	if (vita2d_pool_memalign(corners * size, size) == NULL ||
	    vita2d_pool_memalign(corners * 2, 2) == NULL) {
		fprintf(stderr, "vitasim: frame pool exhausted\n");
		exit(3);
	}
}
void vita2d_pool_reset(void) { pool_used = 0; }
unsigned int vita2d_pool_free_space(void)
{
	return pool_used >= pool_limit ? 0 :
		(unsigned int)(pool_limit - pool_used);
}

void vita2d_draw_rectangle(float x, float y, float w, float h, unsigned int c)
{
	int i, j;
	calls++;
	pool_takes(4, 16);
	for (j = first_px(y); j < first_px(y + h); j++)
		for (i = first_px(x); i < first_px(x + w); i++)
			blend(i, j, c, 255);
}

static float edge(float ax, float ay, float bx, float by, float px, float py)
{
	return (bx - ax) * (py - ay) - (by - ay) * (px - ax);
}

/* The GPU's top-left fill rule: a pixel centre exactly on an edge belongs
 * to the triangle only if that edge is a top or a left one, so two
 * triangles sharing an edge never both draw a pixel (tested for every
 * glyph-quad size: each pixel exactly once). Orientation: positive area. */
static int top_left(float ax, float ay, float bx, float by)
{
	float dx = bx - ax, dy = by - ay;
	return dy < 0 || (dy == 0 && dx > 0);
}

/* Unit 849: the four texels around a place, by how near they are. Clamped at the
 * texture's edges, as frontends/vita/bitmap.c asks for. */
static void sample_smooth(const vita2d_texture *t, float x, float y,
		float out[4])
{
	int k, c, x0, y0;
	float fx, fy;

	x -= 0.5f;
	y -= 0.5f;
	x0 = (int)floorf(x);
	y0 = (int)floorf(y);
	fx = x - x0;
	fy = y - y0;
	for (c = 0; c < 4; c++)
		out[c] = 0;
	for (k = 0; k < 4; k++) {
		int tx = x0 + (k & 1), ty = y0 + (k >> 1);
		float w = ((k & 1) ? fx : 1 - fx) * ((k >> 1) ? fy : 1 - fy);
		const unsigned char *p;

		tx = tx < 0 ? 0 : tx >= (int)t->w ? (int)t->w - 1 : tx;
		ty = ty < 0 ? 0 : ty >= (int)t->h ? (int)t->h - 1 : ty;
		if (t->alpha8) {
			out[3] += w * t->data[(unsigned int)ty * t->stride +
					(unsigned int)tx];
			continue;
		}
		p = t->data + (unsigned int)ty * t->stride +
				(unsigned int)tx * 4;
		for (c = 0; c < 4; c++)
			out[c] += w * p[c];
	}
}

/* vita2d_draw_array_textured (frontends/vita/text.c batches glyphs with
 * it): triangles, texture coordinates interpolated at pixel centres,
 * point sampled, alpha = coverage, tinted with one colour -- the same
 * pixels vita2d_draw_texture_tint_part gives the same quad. */
static void textured_triangle(const vita2d_texture *t,
			      const vita2d_texture_vertex *a,
			      const vita2d_texture_vertex *b,
			      const vita2d_texture_vertex *c,
			      unsigned int color)
{
	float area = edge(a->x, a->y, b->x, b->y, c->x, c->y);
	int minx, maxx, miny, maxy, i, j, bc, ca, ab;

	if (area == 0)
		return;
	if (area < 0) {
		const vita2d_texture_vertex *tmp = b;
		b = c;
		c = tmp;
		area = -area;
	}
	minx = first_px(fminf(a->x, fminf(b->x, c->x)));
	maxx = first_px(fmaxf(a->x, fmaxf(b->x, c->x)));
	miny = first_px(fminf(a->y, fminf(b->y, c->y)));
	maxy = first_px(fmaxf(a->y, fmaxf(b->y, c->y)));
	bc = top_left(b->x, b->y, c->x, c->y);
	ca = top_left(c->x, c->y, a->x, a->y);
	ab = top_left(a->x, a->y, b->x, b->y);
	for (j = miny; j < maxy; j++) {
		for (i = minx; i < maxx; i++) {
			float px = i + 0.5f, py = j + 0.5f;
			float w0 = edge(b->x, b->y, c->x, c->y, px, py);
			float w1 = edge(c->x, c->y, a->x, a->y, px, py);
			float w2 = edge(a->x, a->y, b->x, b->y, px, py);
			float u, v;
			unsigned int tu, tv, cover;
			if (!((w0 > 0 || (w0 == 0 && bc)) &&
			      (w1 > 0 || (w1 == 0 && ca)) &&
			      (w2 > 0 || (w2 == 0 && ab))))
				continue;
			u = (w0 * a->u + w1 * b->u + w2 * c->u) / area;
			v = (w0 * a->v + w1 * b->v + w2 * c->v) / area;
			if (t->smooth || !t->alpha8) {
				float s[4];
				uint32_t m = 0;
				int k;

				if (!t->smooth) {	/* (the middle of one) */
					u = (floorf(u * t->w) + 0.5f) / t->w;
					v = (floorf(v * t->h) + 0.5f) / t->h;
				}
				sample_smooth(t, u * t->w, v * t->h, s);
				if (t->alpha8) {
					blend(i, j, color,
						(unsigned int)(s[3] + 0.5f));
					continue;
				}
				for (k = 0; k < 4; k++)
					m |= (uint32_t)(s[k] * (color >> (k * 8)
						& 0xff) / 255 + 0.5f) << (k * 8);
				blend(i, j, m, 255);
				continue;
			}
			tu = (unsigned int)floorf(u * (float)t->w);
			tv = (unsigned int)floorf(v * (float)t->h);
			if (tu >= t->w || tv >= t->h)
				continue;
			if (t->alpha8)
				cover = t->data[tv * t->stride + tu];
			else
				cover = t->data[tv * t->stride + tu * 4 + 3];
			blend(i, j, color, cover);
		}
	}
}

void vita2d_draw_array_textured(const vita2d_texture *t,
				SceGxmPrimitiveType mode,
				const vita2d_texture_vertex *v, size_t count,
				unsigned int color)
{
	size_t k;

	calls++;
	if (mode != SCE_GXM_PRIMITIVE_TRIANGLES) {
		fprintf(stderr, "vitasim: draw_array_textured: only "
			"SCE_GXM_PRIMITIVE_TRIANGLES is modelled\n");
		exit(6);
	}
	for (k = 0; k + 2 < count; k += 3)
		textured_triangle(t, &v[k], &v[k + 1], &v[k + 2], color);
}

static void fill_triangle(const vita2d_color_vertex *a,
			  const vita2d_color_vertex *b,
			  const vita2d_color_vertex *c)
{
	float area = edge(a->x, a->y, b->x, b->y, c->x, c->y);
	int minx, maxx, miny, maxy, i, j, bc, ca, ab;

	if (area == 0)
		return;
	/* Patch 359: the GPU's top-left rule, as textured_triangle has it.
	 * Every edge used to be inclusive, so a pixel centre on an edge two
	 * triangles share was blended by both: a translucent 1x1 quad (the
	 * antialiased path edges) has its centre on its own diagonal and came
	 * out at double alpha. The Vita draws it once. */
	if (area < 0) {
		const vita2d_color_vertex *tmp = b;
		b = c;
		c = tmp;
	}
	minx = first_px(fminf(a->x, fminf(b->x, c->x)));
	maxx = first_px(fmaxf(a->x, fmaxf(b->x, c->x)));
	miny = first_px(fminf(a->y, fminf(b->y, c->y)));
	maxy = first_px(fmaxf(a->y, fmaxf(b->y, c->y)));
	bc = top_left(b->x, b->y, c->x, c->y);
	ca = top_left(c->x, c->y, a->x, a->y);
	ab = top_left(a->x, a->y, b->x, b->y);
	for (j = miny; j < maxy; j++) {
		for (i = minx; i < maxx; i++) {
			float px = i + 0.5f, py = j + 0.5f;
			float w0 = edge(b->x, b->y, c->x, c->y, px, py);
			float w1 = edge(c->x, c->y, a->x, a->y, px, py);
			float w2 = edge(a->x, a->y, b->x, b->y, px, py);
			if ((w0 > 0 || (w0 == 0 && bc)) &&
			    (w1 > 0 || (w1 == 0 && ca)) &&
			    (w2 > 0 || (w2 == 0 && ab)))
				blend(i, j, a->color, 255);
		}
	}
}

void vita2d_draw_array(SceGxmPrimitiveType mode, const vita2d_color_vertex *v,
		       size_t count)
{
	size_t i;
	calls++;
	if (mode == SCE_GXM_PRIMITIVE_TRIANGLE_FAN) {
		for (i = 1; i + 1 < count; i++)
			fill_triangle(&v[0], &v[i], &v[i + 1]);
	} else if (mode == SCE_GXM_PRIMITIVE_TRIANGLES) {
		for (i = 0; i + 2 < count; i += 3)
			fill_triangle(&v[i], &v[i + 1], &v[i + 2]);
	}
}

void vita2d_draw_line(float x0, float y0, float x1, float y1, unsigned int c)
{
	float dx = x1 - x0, dy = y1 - y0;
	int n = (int)fmaxf(fabsf(dx), fabsf(dy)), k;
	calls++;
	pool_takes(2, 16);
	for (k = 0; k <= n; k++) {
		float t = n ? (float)k / n : 0;
		blend((int)floorf(x0 + dx * t), (int)floorf(y0 + dy * t), c, 255);
	}
}

void vita2d_draw_fill_circle(float x, float y, float r, unsigned int c)
{
	int i, j;
	calls++;
	pool_takes(102, 16);
	for (j = first_px(y - r); j < first_px(y + r); j++)
		for (i = first_px(x - r); i < first_px(x + r); i++) {
			float dx = i + 0.5f - x, dy = j + 0.5f - y;
			if (dx * dx + dy * dy <= r * r)
				blend(i, j, c, 255);
		}
}

vita2d_texture *vita2d_create_empty_texture(unsigned int w, unsigned int h)
{
	vita2d_texture *t = calloc(1, sizeof(*t));
	if (t == NULL)
		return NULL;
	t->w = w;
	t->h = h;
	t->stride = ((w + 7) & ~7u) * 4;	/* vita2d pads rows to 8 px */
	t->data = calloc(t->stride, h);
	if (t->data == NULL) {
		free(t);
		return NULL;
	}
	return t;
}
void vita2d_free_texture(vita2d_texture *t)
{
	if (t != NULL) {
		free(t->data);
		free(t);
	}
}
unsigned int vita2d_texture_get_width(const vita2d_texture *t) { return t->w; }
unsigned int vita2d_texture_get_height(const vita2d_texture *t) { return t->h; }
unsigned int vita2d_texture_get_stride(const vita2d_texture *t) { return t->stride; }
void *vita2d_texture_get_datap(const vita2d_texture *t) { return t->data; }
void vita2d_draw_texture_scale(const vita2d_texture *t, float x, float y,
			       float sx, float sy)
{
	int i, j;
	calls++;
	pool_takes(4, 20);
	for (j = first_px(y); j < first_px(y + t->h * sy); j++)
		for (i = first_px(x); i < first_px(x + t->w * sx); i++) {
			unsigned int u = (unsigned int)((i + 0.5f - x) / sx);
			unsigned int v = (unsigned int)((j + 0.5f - y) / sy);
			const unsigned char *p;
			if (u >= t->w || v >= t->h)
				continue;
			p = t->data + v * t->stride + u * 4;
			blend(i, j, (uint32_t)p[0] | (uint32_t)p[1] << 8 |
			      (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24, 255);
		}
}

/* ---- textures: the text atlas -----------------------------------------
 *
 * frontends/vita/text.c renders glyphs with FreeType into 8-bit alpha
 * textures (SCE_GXM_TEXTURE_FORMAT_U8_R111: white, alpha = the texel) and
 * draws them with vita2d_draw_texture_tint_part(). On the GPU the tint
 * multiplies the texel; here likewise.
 */

vita2d_texture *vita2d_create_empty_texture_format(unsigned int w,
		unsigned int h, SceGxmTextureFormat format)
{
	vita2d_texture *t;

	if (format != SCE_GXM_TEXTURE_FORMAT_U8_R111)
		return vita2d_create_empty_texture(w, h);
	t = calloc(1, sizeof(*t));
	if (t == NULL)
		return NULL;
	t->w = w;
	t->h = h;
	t->stride = (w + 7) & ~7u;	/* vita2d pads rows to 8 texels */
	t->alpha8 = 1;
	t->data = calloc(t->stride, h);
	if (t->data == NULL) {
		free(t);
		return NULL;
	}
	return t;
}

void vita2d_texture_set_filters(vita2d_texture *t, SceGxmTextureFilter min,
				SceGxmTextureFilter mag)
{
	/* Unit 849: vita2d_draw_array_textured() alone samples between texels;
	 * all else that is drawn here is not turned, and exact. */
	(void)min;
	t->smooth = mag == SCE_GXM_TEXTURE_FILTER_LINEAR;
}

void vita2d_draw_texture_tint_part(const vita2d_texture *t, float x, float y,
				   float tx, float ty, float tw, float th,
				   unsigned int color)
{
	int i, j;

	calls++;
	pool_takes(4, 20);
	for (j = 0; j < (int)th; j++)
		for (i = 0; i < (int)tw; i++) {
			unsigned int u = (unsigned int)tx + (unsigned int)i;
			unsigned int v = (unsigned int)ty + (unsigned int)j;
			unsigned int cover;
			if (u >= t->w || v >= t->h)
				continue;
			if (t->alpha8) {
				cover = t->data[v * t->stride + u];
				blend(first_px(x) + i, first_px(y) + j, color,
				      cover);
			} else {
				/* An RGBA8 texture: libvita2d's tint shader
				 * multiplies every channel, texel x tint
				 * (patch 315 draws faded 1:1 bitmaps with a
				 * white tint at the bucket alpha). */
				const unsigned char *p =
					t->data + v * t->stride + u * 4;
				uint32_t m = 0;
				int k;
				for (k = 0; k < 4; k++)
					m |= (uint32_t)((p[k] *
						((color >> (8 * k)) & 0xff)) /
						255) << (8 * k);
				blend(first_px(x) + i, first_px(y) + j, m, 255);
			}
		}
}

/* ---- PNG out --------------------------------------------------------- */

static void put_chunk(FILE *fp, const char *type, const unsigned char *d,
		      uint32_t len)
{
	unsigned char hdr[8];
	uint32_t crc;

	hdr[0] = len >> 24; hdr[1] = len >> 16; hdr[2] = len >> 8; hdr[3] = len;
	memcpy(hdr + 4, type, 4);
	fwrite(hdr, 1, 8, fp);
	if (len)
		fwrite(d, 1, len, fp);
	crc = crc32(crc32(0, (const Bytef *)type, 4), d, len);
	hdr[0] = crc >> 24; hdr[1] = crc >> 16; hdr[2] = crc >> 8; hdr[3] = crc;
	fwrite(hdr, 1, 4, fp);
}

static void write_png(const char *path, const uint32_t *px)
{
	static unsigned char raw[H * (1 + W * 3)];
	unsigned char ihdr[13] = { 0, 0, W >> 8, W & 0xff, 0, 0, H >> 8, H & 0xff,
				   8, 2, 0, 0, 0 };
	uLongf zlen = compressBound(sizeof(raw));
	unsigned char *z = malloc(zlen);
	FILE *fp = fopen(path, "wb");
	int x, y;

	if (fp == NULL || z == NULL) {
		fprintf(stderr, "vitasim: cannot write %s\n", path);
		exit(3);
	}
	for (y = 0; y < H; y++) {
		unsigned char *row = raw + y * (1 + W * 3);
		row[0] = 0;
		for (x = 0; x < W; x++) {
			uint32_t c = px[y * W + x];
			row[1 + x * 3] = c & 0xff;
			row[2 + x * 3] = (c >> 8) & 0xff;
			row[3 + x * 3] = (c >> 16) & 0xff;
		}
	}
	compress2(z, &zlen, raw, sizeof(raw), 6);
	fwrite("\x89PNG\r\n\x1a\n", 1, 8, fp);
	put_chunk(fp, "IHDR", ihdr, 13);
	put_chunk(fp, "IDAT", z, (uint32_t)zlen);
	put_chunk(fp, "IEND", NULL, 0);
	fclose(fp);
	free(z);
}

/* ---- scripted input -------------------------------------------------- */

/* Polls with no new frame before a page counts as settled (~1 s: the
 * frontend sleeps 16 ms per idle poll). */
#define SETTLE_POLLS 60
/* The whole run's poll budget (~16 ms a poll), not a page's: the autotest
 * never advances `page`. 20000 (~5 min) held the ~260 s autotest until
 * patch 205 made each network page's bottom dump wait
 * VITA_SETTLE_EXTRA_MS; run-vita-sim.sh's `timeout 900` still bounds it.
 * 2026-11-22 (patch 437's gate): 60000 polls ran out at ~944 s, 5 pages
 * short of the 328-line main autotest; 75000 (~1180 s) stays inside the
 * main run's `timeout 1200`.
 * 2026-11-25 (patch 447's gate): the main autotest took ~1025 s of that,
 * about 8 page pairs of headroom; 100000 (~1570 s) with the main run's
 * `timeout 1600` and the receiver's `--timeout 1700`, raised together. */
#define MAX_POLLS 100000


/* ---- VITA_SIM_SCRIPT: a scripted session ------------------------------
 *
 * One command per line, run in order, one step per main-loop pass:
 *   settle [MIN_MS]   wait until no frame for ~1 s (and MIN_MS since start)
 *   ready [MAX_MS]    wait until the page's content is current (READY or
 *                     DONE: frontend vitasim_page_ready) and no frame for
 *                     ~1 s, or MAX_MS (default 60000) has passed
 *   done MAX_MS       wait until the page is loaded (DONE), or MAX_MS have passed
 *   wait MS           wall-clock wait
 *   seen N MAX_MS TEXT  wait until log.txt says TEXT for the Nth time
 *   tap X Y           finger down and up at screen X,Y (a click)
 *   drag X0 Y0 X1 Y1  finger drag (a scroll)
 *   press B [B ...]   hold buttons for one pass (CROSS CIRCLE SQUARE
 *                     TRIANGLE START SELECT L R UP DOWN LEFT RIGHT)
 *   stick X Y         park the pointer: left stick (0-255) for one pass
 *   type TEXT         the next text entry (TRIANGLE) returns TEXT
 *   nav URL           navigate (frontend: vitasim_take_command)
 *   eval FILE         run FILE's JavaScript in the page (console.log goes
 *                     to netsurf.log as "[js] ...")
 *   shot NAME         write the last shown frame to $VITA_SIM_OUT/NAME.png
 *   quit              SELECT + START
 * '#' starts a comment. Used to reproduce what a person did on the Vita.
 */
static FILE *script_fp;
static int script_touch, script_tx, script_ty;
static char script_cmd[1100];
static int script_cmd_ready;

/* The frontend's answer (vita/main.c, patch 435). Weak: a test program
 * linking this file without the frontend counts as always ready. */
int vitasim_page_ready(void) __attribute__((weak));

const char *vitasim_take_command(void);
const char *vitasim_take_command(void)
{
	if (!script_cmd_ready)
		return NULL;
	script_cmd_ready = 0;
	return script_cmd;
}

static long now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000L + t.tv_nsec / 1000000L;
}

static unsigned int button_bit(const char *b)
{
	static const struct { const char *n; unsigned int bit; } map[] = {
		{ "CROSS", SCE_CTRL_CROSS }, { "CIRCLE", SCE_CTRL_CIRCLE },
		{ "SQUARE", SCE_CTRL_SQUARE }, { "TRIANGLE", SCE_CTRL_TRIANGLE },
		{ "START", SCE_CTRL_START }, { "SELECT", SCE_CTRL_SELECT },
		{ "L", SCE_CTRL_LTRIGGER }, { "R", SCE_CTRL_RTRIGGER },
		{ "UP", SCE_CTRL_UP }, { "DOWN", SCE_CTRL_DOWN },
		{ "LEFT", SCE_CTRL_LEFT }, { "RIGHT", SCE_CTRL_RIGHT },
	};
	size_t i;
	for (i = 0; i < sizeof(map) / sizeof(map[0]); i++)
		if (strcmp(map[i].n, b) == 0)
			return map[i].bit;
	fprintf(stderr, "vitasim: script: unknown button %s\n", b);
	exit(7);
}

static int script_step(SceCtrlData *pad)
{
	static char line[1100];
	static int have;		/* line holds a command in progress */
	static long t0;
	static unsigned int phase, idle, last_frames;
	static int dx0, dy0, dx1, dy1;
	char *arg;

	if (script_fp == NULL) {
		script_fp = fopen(getenv("VITA_SIM_SCRIPT"), "r");
		if (script_fp == NULL) {
			fprintf(stderr, "vitasim: cannot open script\n");
			exit(3);
		}
	}
	if (frames != last_frames) {
		last_frames = frames;
		idle = 0;
	} else {
		idle++;
	}
	while (!have) {
		char *e;
		if (fgets(line, sizeof(line), script_fp) == NULL) {
			strcpy(line, "quit");
		}
		e = line + strlen(line);
		while (e > line && (e[-1] == '\n' || e[-1] == '\r' ||
			    e[-1] == ' '))
			*--e = '\0';
		if (line[0] != '\0') {
			/* A trailing comment: cut at the first ' #' (a
			 * '#' at the start of the line is handled below;
			 * arguments never contain '#'). */
			e = line;
			while ((e = strchr(e, '#')) != NULL) {
				if (e == line || e[-1] == ' ') {
					*e = '\0';
					break;
				}
				e++;
			}
		}
		if (line[0] == '\0' || line[0] == '#')
			continue;
		have = 1;
		phase = 0;
		t0 = now_ms();
		printf("vitasim: script: %s\n", line);
		fflush(stdout);
	}
	arg = strchr(line, ' ');
	arg = arg ? arg + 1 : line + strlen(line);

	if (strncmp(line, "settle", 6) == 0) {
		long min = atol(arg);
		if (phase == 0) { idle = 0; phase = 1; }
		if (idle >= SETTLE_POLLS && now_ms() - t0 >= min)
			have = 0;
		if (now_ms() - t0 > 600000) {
			fprintf(stderr, "vitasim: script: settle timed out\n");
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "ready", 5) == 0) {
		long max = atol(arg);
		int ok;
		if (max <= 0)
			max = 60000;
		/* idle carries over from the settle before it: a page already
		 * ready and quiet goes on at once */
		ok = vitasim_page_ready == NULL || vitasim_page_ready();
		if (!ok)
			idle = 0;
		if (ok && idle >= SETTLE_POLLS) {
			printf("vitasim: script: ready after %ld ms\n",
			       now_ms() - t0);
			fflush(stdout);
			have = 0;
		} else if (now_ms() - t0 >= max) {
			printf("vitasim: script: ready timed out after %ld ms "
			       "(content %s)\n", max, ok ? "ready" : "not ready");
			fflush(stdout);
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "done ", 5) == 0) {
		/* unit 817: the load event is over, or MAX ms are */
		if (vitasim_page_ready == NULL || vitasim_page_ready() >= 2 ||
		    now_ms() - t0 >= atol(arg)) {
			printf("vitasim: script: done after %ld ms\n",
			       now_ms() - t0);
			fflush(stdout);
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "seen ", 5) == 0) {
		/* unit 864: a check that gave a page 4.5 s failed when the
		 * machine was busy; looked at every 50 ms */
		static long looked;
		int want = 0, skip = 0, n = 0;
		long max = 0;

		if (now_ms() - looked < 50)
			return 1;
		looked = now_ms();
		sscanf(arg, "%d %ld %n", &want, &max, &skip);
		if (skip > 0) {
			FILE *lf = fopen("ux0:data/VitaBrowser/log.txt", "r");
			static char l[2000];

			while (lf != NULL && fgets(l, sizeof(l), lf) != NULL)
				n += strstr(l, arg + skip) != NULL;
			if (lf != NULL)
				fclose(lf);
		}
		if (n >= want || now_ms() - t0 >= max) {
			printf("vitasim: script: seen %d of %d after %ld ms\n",
			       n, want, now_ms() - t0);
			fflush(stdout);
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "wait ", 5) == 0) {
		if (now_ms() - t0 >= atol(arg))
			have = 0;
		return 1;
	}
	if (strncmp(line, "tap ", 4) == 0) {
		/* down for two passes, up: under TAP_MAX_MS at any pace */
		if (phase < 2) {
			sscanf(arg, "%d %d", &script_tx, &script_ty);
			script_touch = 1;
			phase++;
		} else {
			script_touch = 0;
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "drag ", 5) == 0) {
		if (phase == 0)
			sscanf(arg, "%d %d %d %d", &dx0, &dy0, &dx1, &dy1);
		if (phase <= 10) {
			script_touch = 1;
			script_tx = dx0 + (dx1 - dx0) * (int)phase / 10;
			script_ty = dy0 + (dy1 - dy0) * (int)phase / 10;
			phase++;
		} else {
			script_touch = 0;
			have = 0;
		}
		return 1;
	}
	if (strncmp(line, "press ", 6) == 0) {
		char buf[200], *tok, *save = NULL;
		snprintf(buf, sizeof(buf), "%s", arg);
		for (tok = strtok_r(buf, " ", &save); tok != NULL;
		     tok = strtok_r(NULL, " ", &save))
			pad->buttons |= button_bit(tok);
		have = 0;
		return 1;
	}
	if (strncmp(line, "stick ", 6) == 0) {
		int x = 128, y = 128;
		sscanf(arg, "%d %d", &x, &y);
		pad->lx = (unsigned char)x;
		pad->ly = (unsigned char)y;
		have = 0;
		return 1;
	}
	if (strncmp(line, "type ", 5) == 0) {
		setenv("VITA_SIM_TYPE", arg, 1);
		have = 0;
		return 1;
	}
	if (strncmp(line, "nav ", 4) == 0 || strncmp(line, "eval ", 5) == 0) {
		snprintf(script_cmd, sizeof(script_cmd), "%s", line);
		script_cmd_ready = 1;
		have = 0;
		return 1;
	}
	if (strncmp(line, "shot ", 5) == 0) {
		const char *out = getenv("VITA_SIM_OUT");
		char path[1024];
		snprintf(path, sizeof(path), "%s/%s.png", out ? out : ".", arg);
		write_png(path, shown);
		printf("vitasim: script: wrote %s\n", path);
		have = 0;
		return 1;
	}
	if (strcmp(line, "quit") == 0) {
		pad->buttons = SCE_CTRL_SELECT | SCE_CTRL_START;
		return 1;
	}
	fprintf(stderr, "vitasim: script: unknown command: %s\n", line);
	exit(7);
}

int sceCtrlSetSamplingMode(SceCtrlPadInputMode mode) { (void)mode; return 0; }

int sceCtrlPeekBufferPositive(int port, SceCtrlData *pad, int count)
{
	static unsigned int polls, idle, last_frames, page, frames_at_press;
	const char *out = getenv("VITA_SIM_OUT");
	const char *pages_s = getenv("VITA_SIM_PAGES");
	unsigned int pages = pages_s ? (unsigned int)atoi(pages_s) : 1;

	memset(pad, 0, sizeof(*pad));
	pad->lx = pad->ly = pad->rx = pad->ry = 128;
	/* VITA_SIM_SLOW_MS: the Vita's pace. Every main-loop pass reads the
	 * pad once, so a delay here stretches everything the loop drives --
	 * fetches, parsing, layout -- while page timers stay wall-clock. Run
	 * 12 on the device: a page loaded in 1.4 s, drawing nothing, then its
	 * own 300 ms timer navigated; the simulator loaded it in 0.17 s and
	 * never showed the autotest settling in between. */
	{
		static int slow = -1;
		if (slow < 0) {
			const char *s = getenv("VITA_SIM_SLOW_MS");
			slow = s ? atoi(s) : 0;
		}
		if (slow > 0)
			usleep((useconds_t)slow * 1000);
	}
	if (getenv("VITA_SIM_SCRIPT") != NULL)
		return script_step(pad);
	if (++polls > MAX_POLLS) {
		fprintf(stderr, "vitasim: timed out on page %u\n", page);
		exit(4);
	}
	if (getenv("VITA_SIM_AUTOTEST") != NULL) {
		static int started;
		if (started) {
			if (access("ux0:data/VitaBrowser/autotest.done", F_OK) == 0) {
				printf("vitasim: autotest done after %u frames\n",
				       frames);
				pad->buttons = SCE_CTRL_SELECT |
					       SCE_CTRL_START;
			}
			return 1;
		}
		if (frames != last_frames) {
			last_frames = frames;
			idle = 0;
			return 1;
		}
		if (++idle >= SETTLE_POLLS) {
			started = 1;
			pad->buttons = SCE_CTRL_SELECT | SCE_CTRL_SQUARE;
		}
		return 1;
	}
	if (frames != last_frames) {
		last_frames = frames;
		idle = 0;
		return 1;
	}
	if (++idle < SETTLE_POLLS)
		return 1;
	/* VITA_SIM_MIN_MS: a live page draws nothing while it loads, so give
	 * each page at least this long before it may count as settled. */
	{
		static struct timespec t0;
		static unsigned int t0_page = ~0u;
		struct timespec now;
		const char *m = getenv("VITA_SIM_MIN_MS");
		long ms;
		clock_gettime(CLOCK_MONOTONIC, &now);
		if (t0_page != page) {
			t0_page = page;
			t0 = now;
		}
		ms = (now.tv_sec - t0.tv_sec) * 1000 +
			(now.tv_nsec - t0.tv_nsec) / 1000000;
		if (m != NULL && ms < atol(m))
			return 1;
	}

	/* VITA_SIM_DUMP: before moving on, have the frontend dump this page's
	 * plot stream (SELECT + CIRCLE, ux0:data/VitaBrowser/manual-*.plot)
	 * and settle again -- a text-level record of what a live page drew. */
	{
		static unsigned int dumped_page = ~0u;
		if (getenv("VITA_SIM_DUMP") != NULL && dumped_page != page) {
			dumped_page = page;
			idle = 0;
			pad->buttons = SCE_CTRL_SELECT | SCE_CTRL_CIRCLE;
			return 1;
		}
	}

	/* VITA_SIM_SHOT: likewise take the frontend's own screenshot
	 * (SELECT + CROSS, ux0:data/VitaBrowser/shot-*.png). */
	{
		static unsigned int shot_page = ~0u;
		if (getenv("VITA_SIM_SHOT") != NULL && shot_page != page) {
			shot_page = page;
			idle = 0;
			pad->buttons = SCE_CTRL_SELECT | SCE_CTRL_CROSS;
			return 1;
		}
	}

	/* Settled: record this page, then move on. */
	if (frames == 0) {
		fprintf(stderr, "vitasim: page %u never drew a frame\n", page);
		exit(5);
	}
	if (page > 0 && frames == frames_at_press) {
		fprintf(stderr, "vitasim: page %u drew no new frame\n", page);
		sim_failures++;
	}
	if (out != NULL) {
		char path[1024];
		snprintf(path, sizeof(path), "%s/page-%02u.png", out, page);
		write_png(path, shown);
	}
	if (anim_frames != 0)	/* unit 635 */
		printf("vitasim: %u animation-only frames so far (not counted)\n",
		       anim_frames);
	printf("vitasim: page %u settled after %u frames, %u draw calls total\n",
	       page, frames, calls);
	idle = 0;
	page++;
	frames_at_press = frames;
	/* The test functions are SELECT combinations (frontends/vita/main.c):
	 * SELECT + R the next test page, SELECT + START quit. */
	pad->buttons = SCE_CTRL_SELECT |
		((page >= pages) ? SCE_CTRL_START : SCE_CTRL_RTRIGGER);
	return 1;
}

/* ---- touch: no finger on the panel (the interaction pass scripts its
 * own touches, above the SDK) ------------------------------------------ */

int sceTouchSetSamplingState(uint32_t port, SceTouchSamplingState state)
{
	(void)port;
	(void)state;
	return 0;
}

int sceTouchPeek(uint32_t port, SceTouchData *pData, uint32_t nBufs)
{
	(void)port;
	(void)nBufs;
	memset(pData, 0, sizeof(*pData));
	if (script_touch) {
		pData->reportNum = 1;
		pData->report[0].x = (uint16_t)(script_tx * 2);
		pData->report[0].y = (uint16_t)(script_ty * 2);
	}
	return 1;
}

/* ---- kernel ---------------------------------------------------------- */

int sceKernelDelayThread(SceUInt delay)
{
	usleep(delay);
	return 0;
}

int sceKernelExitProcess(int res)
{
	exit(sim_failures ? 6 : res);
}

/* ---- newlib gaps ------------------------------------------------------- */

/* vitaSDK's newlib is built without iconv converters: its alias table is
 * empty, so every iconv_open() fails with EINVAL (checked with nm/objdump
 * on arm-vita-eabi/lib/libc.a). Defined in the executable, this wins over
 * glibc's for every caller, including the static engine libraries. */
iconv_t iconv_open(const char *tocode, const char *fromcode)
{
	(void)tocode;
	(void)fromcode;
	errno = EINVAL;
	return (iconv_t)-1;
}

/* ---- test hook --------------------------------------------------------- */

/* Called by frontends/vita (VITA_HOST_SIM) with the page drawn but before
 * the HUD: writes that frame to $VITA_SIM_SNAP/<name>.png, so the autotest's
 * clip-mode passes can be compared pixel for pixel. */
void vitasim_snapshot(const char *name);
void vitasim_snapshot(const char *name)
{
	const char *dir = getenv("VITA_SIM_SNAP");
	char path[1024];

	if (dir == NULL)
		return;
	snprintf(path, sizeof(path), "%s/%s.png", dir, name);
	write_png(path, back);
}
