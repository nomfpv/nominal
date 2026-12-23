// The light of nominal in Windows Terminal, drawn by the graphics card at full resolution.
// nominal paints areas in a few colors that nothing else uses (see key below), and this puts a picture there:
//   1  the start screen: a mosaic behind the logo in liquid silver
//   2  the card in the side column: the mosaic, and light that travels along its border
//   3  the line above the input: a beam with its bloom
//   4  how far the workers are: a tube that fills with liquid light
//   5  the light of one worker, and 6 the same for the worker below it
// Everything else on the screen passes through untouched, so text stays exactly as it is.
//
// The looks follow img-fx, metal-fx and border-beam by Jakub Antalik (MIT), the noise is webgl-noise by Ashima Arts and
// Stefan Gustavson (MIT). Their notices are in THIRD_PARTY.md.

Texture2D shaderTexture;
SamplerState samplerState;
cbuffer PixelShaderSettings {
  float Time;
  float Scale;
  float2 Resolution;
  float4 Background;
};

static const float3 GROUND = float3(14, 14, 16) / 255.0;
static const float3 ACCENT = float3(164, 188, 255) / 255.0;

// ---- What nominal says: red is the area, green the color, blue how strong it is

int3 raw(int2 p) {
  return int3(shaderTexture.Load(int3(p, 0)).rgb * 255.0 + 0.5);
}
int area(int3 c) {
  return c.r >= 1 && c.r <= 6 && c.g >= 4 && c.g <= 60 && (c.g & 3) == 0 && c.b >= 8 && c.b <= 132 && (c.b & 3) == 0 ? c.r : 0;
}
// The box of the area around p: left, top, right, bottom. The longest step up and down is shorter than the gap to the next
// area of that kind: the light of another worker is only a line of text away.
float4 box(int2 p, int id) {
  int4 n = 0;
  [loop] for (int k = 0; k < 4; k++) {
    int2 dir = k == 0 ? int2(-1, 0) : k == 1 ? int2(0, -1) : k == 2 ? int2(1, 0) : int2(0, 1);
    int far = 0, stride = id >= 4 && dir.y != 0 ? 8 : 256;
    [loop] for (int i = 0; i < 26 && stride > 0; i++) {
      int2 q = p + dir * (far + stride);
      if (all(q >= 0) && all(q < int2(Resolution)) && area(raw(q)) == id) far += stride;
      else stride >>= 1;
    }
    n += far * int4(k == 0, k == 1, k == 2, k == 3);
  }
  return float4(p - n.xy, p + n.zw + 1);
}

static const float3 PEAK[13] = {
  float3(1.00, .54, .28), float3(.96, .50, .36), float3(.36, .60, 1.0), float3(1.0, .62, .20), float3(.34, .50, 1.0), // models
  float3(.24, .84, .68),
  float3(.60, .56, .72), float3(.68, .50, 1.0), float3(1.0, .54, .28), float3(.30, .64, 1.0), // waiting, thinking, writing, tool
  float3(.40, .80, .52), float3(1.0, .34, .34), float3(.42, .42, .44) }; // done, failed, rest

// ---- Noise

float3 mod289(float3 x) { return x - floor(x / 289.0) * 289.0; }
float2 mod289(float2 x) { return x - floor(x / 289.0) * 289.0; }
float3 permute(float3 x) { return mod289((x * 34.0 + 1.0) * x); }
float snoise(float2 v) {
  const float4 C = float4(0.211324865405187, 0.366025403784439, -0.577350269189626, 0.024390243902439);
  float2 i = floor(v + dot(v, C.yy));
  float2 x0 = v - i + dot(i, C.xx);
  float2 i1 = x0.x > x0.y ? float2(1, 0) : float2(0, 1);
  float4 x12 = x0.xyxy + C.xxzz;
  x12.xy -= i1;
  i = mod289(i);
  float3 p = permute(permute(i.y + float3(0, i1.y, 1)) + i.x + float3(0, i1.x, 1));
  float3 m = max(0.5 - float3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0);
  m *= m; m *= m;
  float3 x = 2.0 * frac(p * C.www) - 1.0;
  float3 h = abs(x) - 0.5;
  float3 a0 = x - floor(x + 0.5);
  m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
  float3 g = float3(a0.x * x0.x + h.x * x0.y, a0.yz * x12.xz + h.yz * x12.yw);
  return 130.0 * dot(m, g);
}
float hash(float2 p) { return frac(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }

// ---- The mosaic: ridges of light that drift through small cells

// Two values of noise in two octaves at once
float2 warp(float2 p, float2 a, float2 b) {
  float2 v = 0;
  [loop] for (int i = 0; i < 4; i++) {
    float n = snoise((p + (i < 2 ? a : b)) * (i & 1 ? 2.0 : 1.0)) * (i & 1 ? 0.15 : 0.3);
    v += i < 2 ? float2(n, 0) : float2(0, n);
  }
  return v;
}

float3 blend(float a, float b, float c, float3 peak) {
  a = saturate(a); a *= a;
  b = saturate(b); b *= b;
  c = saturate(c); c *= c;
  float d = saturate(a * 0.7 + c * 0.3); d *= d;
  float e = saturate(b * 0.5 + c * 0.5); e *= e;
  const float3 ink = float3(0.89, 0.89, 0.9);
  float3 sum = lerp(GROUND, ink, 0.1) * a + lerp(GROUND, lerp(ink, peak, 0.35), 0.34) * b + lerp(GROUND, lerp(ink, peak, 0.45), 0.72) * c + GROUND * d + peak * 1.15 * e;
  return sum / max(a + b + c + d + e, 0.001);
}

// px: place in pixels, middle: the center of the picture, unit: pixels that count as one edge of the field
float3 mosaic(float2 px, float2 middle, float unit, float cell, float t, float3 peak, out float2 cellAt) {
  float2 g = (px - middle) / cell;
  cellAt = floor(g);
  float2 p = (cellAt + 0.5) * cell / unit;
  p.x += t * 0.15;
  float2 w = 0, w2 = 0;
  [loop] for (int i = 0; i < 2; i++) {
    float t2 = i ? t * 0.3 : t * 0.5;
    w = w2;
    w2 = warp(i ? p * 0.4 + w * 0.3 : p * 0.7, float2(t2 * 0.1, 0), float2(5.0, t2 * 0.12 + 5.0));
  }
  float2 wp = p + w * 0.58;
  float n1 = snoise(wp * 1.72 + t * 0.14);
  float n2 = snoise((wp + w2 * 0.12) * 2.4 + float2(3, 7) - t * 0.1);
  float r1 = pow(max(1.0 - abs(n1), 0.0), 11.24);
  float r2 = pow(max(1.0 - abs(n2), 0.0), 9.2);
  float base = (n1 + n2) * 0.25 + 0.5;
  float3 col = blend(base * 0.6 + r1 * 1.2, (1.0 - base) * 0.6 + r2, r1 * 0.8 + r2 * 0.6, peak);
  // Waves that make cells brighter and let them grow over their gaps
  float lw = (sin(p.x * 3.0 + t * 1.5) * 0.5 + 0.5) * (sin(p.y * 2.5 - t * 1.1) * 0.5 + 0.5) + (snoise(p * 2.0 + t * 0.6) * 0.5 + 0.5) * 0.3;
  float hl = saturate(lw); hl *= hl;
  float gap = max(0.049 * 11.5 / cell, 1.0 / cell) / (1.0 + smoothstep(0.2, 0.8, hl) * 0.96);
  float2 l = frac(g);
  float mask = step(gap, l.x) * step(l.x, 1.0 - gap * 0.5) * step(gap, l.y) * step(l.y, 1.0 - gap * 0.5);
  float h = hl * 0.2;
  float lum = dot(col, float3(0.299, 0.587, 0.114));
  float a = lerp(0.44, 0.68, mask) * smoothstep(0.0, 0.33, abs(lum - GROUND.r));
  col = min(col * (1.0 + h * 2.5) + h * h * 0.3, 1.0);
  return lerp(GROUND, col, a * lerp(0.62, 1.0, mask));
}

// ---- Liquid silver

float fbm5(float2 p) {
  float v = 0, a = 0.5;
  [loop] for (int i = 0; i < 5; i++) { v += a * snoise(p); p *= 2.0; a *= 0.5; }
  return v;
}
float3 silver(float2 p, float t) {
  float F = 3.0 + 0.68 * 8.0;
  p += float2(0.026, 0.148) * t;
  float v = sin(p.x * F + t) + sin(p.y * F + t * 1.3) + sin((p.x + p.y) * F * 0.7 + t * 0.7) + sin(length(p) * F * 0.8 - t * 1.5);
  v += (fbm5(p + float2(t * 0.1, 0)) + fbm5(p + float2(5, t * 0.12 + 5))) * 0.18;
  v = smoothstep(0, 1, v * 0.4 + 0.5);
  const float stops[5] = { 0.30, 0.87, 0.52, 0.98, 0.36 };
  float sum = 0, all = 0.0001;
  [unroll] for (int i = 0; i < 5; i++) {
    float d = v - i * 0.25, w = exp(-64.0 * d * d);
    sum += stops[i] * w; all += w;
  }
  float g = sum / all;
  return g * lerp(float3(0.95, 0.97, 1.03), float3(1.03, 1.0, 0.96), v);
}

// ---- The logo as strokes, in units of the height of a small letter. y goes down, 0 is the top of the small letters.

float seg(float2 p, float2 a, float2 b) {
  float2 q = p - a, d = b - a;
  return length(q - d * saturate(dot(q, d) / dot(d, d)));
}
// The upper half of a ring with legs down to the ground
float arch(float2 p, float x, float r) {
  p.x -= x + r;
  return p.y < r ? abs(length(p - float2(0, r)) - r) : length(float2(abs(p.x) - r, max(p.y - 1.0, 0)));
}
float ring(float2 p, float x) { return abs(length(p - float2(x + 0.5, 0.5)) - 0.5); }
static const float WIDE = 7.48;
float logo(float2 p) {
  p.x += WIDE * 0.5;
  float d = min(seg(p, float2(0, 0), float2(0, 1)), arch(p, 0, 0.41));                       // n
  d = min(d, ring(p, 1.22));                                                                 // o
  d = min(d, seg(p, float2(2.62, 0), float2(2.62, 1)));                                      // m
  d = min(d, min(arch(p, 2.62, 0.36), arch(p, 3.34, 0.36)));
  d = min(d, seg(p, float2(4.46, 0), float2(4.46, 1)));                                      // i
  d = min(d, min(seg(p, float2(4.86, 0), float2(4.86, 1)), arch(p, 4.86, 0.41)));            // n
  d = min(d, min(ring(p, 6.08), seg(p, float2(7.08, 0), float2(7.08, 1))));            // a
  d = min(d, seg(p, float2(7.48, -0.52), float2(7.48, 1)));                                  // l
  return d - 0.098;
}

// The letters at p: how far away their edge is, where it turns to, and how round it is there
struct Drop { float d; float2 n; float rim; float bend; };
Drop drop(float2 p) {
  Drop o;
  o.d = logo(p);
  o.n = float2(logo(p + float2(0.012, 0)) - o.d, logo(p + float2(0, 0.012)) - o.d) / 0.012;
  o.rim = saturate(1.0 + o.d / 0.098);
  o.bend = o.rim * o.rim * o.rim;
  return o;
}
static const float2 LAMP = float2(4.46 - WIDE * 0.5, -0.42); // the dot of the i
static const float2 RISE = float2(0, 0.36);

float3 hero(float2 c, float tall, float unit, float3 pic, float2 cellAt, float cell, Drop o, float3 metal, float3 peak, float power) {
  float t = Time;
  // Comes in cell by cell from the middle, and fades out toward every edge
  float2 half_ = float2(Resolution.x, tall) * 0.5, cellMid = (cellAt + 0.5) * cell;
  float come = saturate((power * 1.5 - length(cellMid / half_) * 0.72 - hash(cellAt) * 0.22) * 6.0);
  float2 e = abs(c / half_);
  float edge = smoothstep(1.0, 0.25, e.x) * smoothstep(1.0, 0.3, e.y);

  float2 p = c / unit + RISE, q = p - LAMP;
  float d = o.d;
  // Quiet around the letters
  float quiet = lerp(0.16, 1.0, smoothstep(0.0, 1.5, d));
  // The dot of the i is a lamp: it lights the cells around it, and now and then a wave runs out from it through all of them
  float away = length(cellMid / unit + RISE - LAMP);
  float breath = 0.85 + 0.15 * sin(t * 1.6);
  float beat = frac(t / 7.0) * 7.0;
  float ripple = (away - beat * 1.9) * 2.6;
  float wave = exp(-ripple * ripple) * exp(-beat * 0.75) * smoothstep(0.0, 0.3, beat);
  float3 body = pic - GROUND;
  float3 col = GROUND + body * (1.0 + wave * 2.2) + (peak * 0.20 * wave + ACCENT * 0.30 * breath * exp(-away * 1.25)) * (0.35 + 0.65 * smoothstep(0.0, 0.12, dot(body, 0.34)));
  col = lerp(GROUND, col, come * edge * lerp(quiet, 1.0, saturate(exp(-away * 1.1) + wave * 0.6)));

  float show = smoothstep(0.15, 0.75, power - abs(p.x) * 0.06);
  float px1 = 1.0 / unit;
  float dotd = length(q) - 0.135;
  col += ACCENT * exp(-max(dotd, 0) * 5.0) * 0.24 * breath * show;
  // A soft shadow lifts the letters from the ground
  col *= 1.0 - 0.45 * exp(-max(d - 0.045 * o.n.y, 0) * 9.0) * show;
  // Rounded like a drop: the edge turns away, so it mirrors another part of the light
  metal *= 0.92 + 0.34 * dot(o.n, normalize(float2(-0.45, -1.0))) * o.bend;
  float shine = saturate(dot(o.n, normalize(float2(-0.4, -1.0))));
  metal += shine * shine * shine * smoothstep(0.55, 0.95, o.rim) * 0.42;
  // Lamplight on the silver, where it faces the lamp
  metal += ACCENT * saturate(0.35 + dot(o.n, -normalize(q)) * o.bend) * exp(-max(dotd, 0) * 1.7) * 0.75 * breath;
  col = lerp(col, saturate(metal), smoothstep(px1, -px1, d) * show);
  float3 lamp = ACCENT * (0.94 + 0.12 * breath) + saturate(-dotd * 3.0 - q.y * 1.4) * 0.22;
  return lerp(col, lamp, smoothstep(px1, -px1, dotd) * show);
}

// ---- Light along an edge

float blob(float2 d, float2 size) { return saturate(1.0 - length(d / size)); }
static const float3 HUES[9] = {
  float3(1, .20, .39), float3(.16, .71, .86), float3(.20, .78, .31), float3(.71, .16, .94), float3(1, .63, .12),
  float3(.39, .27, 1), float3(.16, .55, 1), float3(.94, .20, .71), float3(.12, .73, .67) };
static const float4 PLACE[9] = { // width, height, x, how much of the glow
  float4(36, 36, 0, .48), float4(30, 32, 39, .42), float4(33, 28, -36, .48), float4(29, 34, -54, .42), float4(27, 30, 51, .50),
  float4(36, 24, 21, .45), float4(30, 22, -21, .40), float4(25, 28, 66, .45), float4(23, 30, -66, .52) };

// x: along the edge from the middle of the light, y: away from the edge, both in pixels. rgb of the line, and of the glow.
void beam(float2 d, float wide, float high, float3 tint, out float3 stroke, out float3 glow) {
  stroke = 0; glow = 0;
  [loop] for (int i = 0; i < 9; i++) {
    float3 hue = lerp(HUES[i], tint, 0.35);
    float2 size = PLACE[i].xy * float2(wide, high);
    float b = blob(d - float2(PLACE[i].z * wide, 0), size);
    stroke = max(stroke, hue * b * 1.25);
    glow += hue * b * b * PLACE[i].w * 0.62;
  }
  float hot = blob(d, float2(30 * wide, 26 * high));
  stroke += hot * hot * 0.75;
  glow += hot * hot * hot * 0.12;
}

float3 tube(float2 px, float4 b, float3 fluid, float3 peak, float share) {
  float2 mid = (b.xy + b.zw) * 0.5, c = px - mid;
  float tall = (b.w - b.y) * 0.25, wide = (b.z - b.x) * 0.5 - 1.0;
  float d = length(float2(max(abs(c.x) - wide + tall, 0), c.y)) - tall; // below zero inside
  float inside = smoothstep(0.6, -0.6, d);
  float front = b.x + 1.0 + share * wide * 2.0;
  float3 col = GROUND + inside * 0.045 + 0.10 * saturate(1.0 - abs(d + 0.5 * Scale) / (0.7 * Scale));
  // The surface moves a little until it is full
  float moves = share > 0.99 ? 0.0 : 1.0;
  float full = smoothstep(0.8, -0.8, px.x - front - moves * sin(c.y * 0.55 / Scale + Time * 3.1) * 0.9 * Scale);
  fluid *= lerp(float3(1, 1, 1), peak, 0.78);
  fluid = lerp(peak * 0.62, fluid, 0.5) * (0.80 + 0.45 * saturate(-c.y / tall * 0.8 + 0.3));
  float swell = (px.x - lerp(b.x - 40.0 * Scale, front, frac(Time / 2.6))) / (15.0 * Scale);
  fluid += peak * exp(-swell * swell) * 0.55;
  float some = step(0.01, share);
  col = lerp(col, saturate(fluid), full * inside * some);
  float2 tip = float2(px.x - front, c.y) / Scale;
  return col + peak * exp(-dot(tip, tip) / 60.0) * 0.38 * some * moves * (0.8 + 0.2 * sin(Time * 4.0));
}

float3 lane(float2 px, float4 b, int color, float3 peak, float power) {
  float wide = b.z - b.x, u = (px.x - b.x) / wide, y = abs(px.y - (b.y + b.w) * 0.5) * 22.0 / (b.w - b.y);
  float ends = smoothstep(0.0, 0.10, min(u, 1.0 - u));
  float hair = smoothstep(1.1, 0.4, y);
  float3 col = GROUND + hair * ends * 0.10;
  // Ended: it stands still. About to start: it breathes.
  float still = color >= 10 ? 0.42 : color == 6 ? 0.16 + 0.14 * sin(Time * 2.4 + b.y) : 0.0;
  if (still > 0.0) return col + peak * ends * (hair * still + exp(-y * y / 9.0) * 0.07);
  float shift = hash(float2(b.y, 7.0));
  float body = smoothstep(1.5, 0.5, y);
  [loop] for (int k = 0; k < 2; k++) {
    float head = lerp(-0.15, 1.75, frac(Time / (1.7 + shift * 0.5) + shift + k * 0.5));
    float behind = (head - u) * wide / Scale;
    float tail = exp(behind < 0 ? behind * 0.5 : -behind / 30.0);
    float core = exp(-behind * behind / 26.0);
    col += power * ends * (k ? 0.6 : 1.0) * (peak * tail * (body * 0.85 + exp(-y * y / 14.0) * 0.20) + core * (body * 0.75 + peak * exp(-y * y / 22.0) * 0.34));
  }
  return col;
}

// The compiler copies a function to every place that calls it, and Windows Terminal compiles all of this again for every new
// window. So what is expensive is called in one place only, here: box, mosaic, silver, beam. Check with tools/compile_time.py.
float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD) : SV_TARGET {
  int2 at = int2(pos.xy);
  float4 here = shaderTexture.Load(int3(at, 0));
  int3 key = int3(here.rgb * 255.0 + 0.5);
  int id = area(key);
  [branch] if (id == 0) return here;
  float2 px = pos.xy;
  int color = (key.g - 4) >> 2;
  float3 peak = PEAK[clamp(color, 0, 12)];
  float power = (key.b - 8) / 124.0;

  // The start screen is measured at the left edge, where no window of maki lies over it
  int2 probe = int2(min(px.x, 40.0 * Scale), px.y);
  if (id != 1 || area(raw(probe)) != 1) probe = at;
  float4 b = box(probe, id);
  float2 mid = (b.xy + b.zw) * 0.5, size = b.zw - b.xy;
  if (id == 1) mid.x = Resolution.x * 0.5;
  float2 c = px - mid;
  float unit = min(Resolution.x * 0.5 / (WIDE + 0.4), size.y * 0.24);

  float3 pic = GROUND;
  float2 cellAt = 0;
  float cell = id == 1 ? max(floor(11.0 * Scale), 6.0) : max(floor(8.0 * Scale), 5.0);
  [branch] if (id <= 2) pic = mosaic(px, mid, (id == 1 ? 330.0 : 210.0) * Scale, cell, id == 1 ? Time * 0.3 + 40.0 : Time * 0.42, peak, cellAt);

  Drop o = (Drop)0;
  float2 look = float2(c.x, c.y * 1.6) / (120.0 * Scale);
  [branch] if (id == 1) {
    o = drop(c / unit + RISE);
    look = (c / unit + RISE) * float2(0.30, 0.42) + o.n * o.bend * 0.20;
  }
  float3 metal = 0;
  [branch] if (id == 4 || (id == 1 && o.d < 1.5 / unit)) metal = silver(look, Time * (id == 1 ? 0.42 : 0.5));

  float3 col;
  [branch] if (id == 1) col = hero(c, size.y, unit, pic, cellAt, cell, o, metal, peak, power);
  else if (id == 4) col = tube(px, b, metal, peak, power);
  else if (id >= 5) col = lane(px, b, color, peak, power);
  else {
    // The card with light that runs around on its border, and the line with light that runs along it
    bool card = id == 2;
    float2 half_ = size * 0.5 - 1.0;
    float R = 11.0 * Scale;
    float2 q = abs(c) - half_ + R;
    float d = length(max(q, 0)) + min(max(q.x, q.y), 0) - R; // below zero inside
    float under = b.w - px.y - 0.5, u = (px.x - b.x) / size.x, ends = min(u, 1.0 - u);
    float inside = 1.0, stroke_, round_ = 4.0 * (half_.x + half_.y), s = 0;
    if (card) {
      inside = smoothstep(0.5, -0.5, d);
      stroke_ = saturate(1.0 - abs(d + 0.5 * Scale) / (0.75 * Scale));
      col = lerp(GROUND, GROUND * 0.86 + (pic - GROUND) * smoothstep(0.0, 26.0 * Scale, -d) * (0.22 + 0.58 * power), inside);
      col = lerp(col, float3(0.24, 0.24, 0.245), stroke_);
      s = abs(c.x) * half_.y > abs(c.y) * half_.x // place on the border, clockwise from the upper left
        ? (c.x > 0 ? 2.0 * half_.x + c.y + half_.y : 4.0 * half_.x + 2.0 * half_.y + half_.y - c.y)
        : (c.y < 0 ? c.x + half_.x : 2.0 * half_.x + 2.0 * half_.y + half_.x - c.x);
    } else {
      stroke_ = under < max(1.0, floor(Scale)) ? 1.0 : 0.0;
      col = GROUND + stroke_ * 0.13 * smoothstep(0.0, 0.04, ends) * (0.35 + 0.65 * power);
    }
    float3 sum = 0;
    [loop] for (int k = 0; k < 2; k++) {
      float2 off;
      if (card) {
        off = float2(s - frac(Time / 3.4 + k * 0.5) * round_, -d);
        off.x -= round_ * floor(off.x / round_ + 0.5);
      } else {
        off = float2(px.x - b.x - lerp(-0.12, 1.12, frac(Time / 4.2 + k * 0.5)) * size.x, under);
      }
      float swell = 1.0 + 0.25 * sin(Time * 2.1 + k * 2.0);
      float3 stroke, glow;
      beam(off, (card ? 1.25 : 2.5 * swell) * Scale, (card ? 1.0 : 0.95) * Scale, peak, stroke, glow);
      sum += (stroke * stroke_ + glow * inside * (card ? 1.1 : 1.5)) * (k ? (card ? 0.55 : 0.6) : 1.0);
    }
    col += sum * power * (card ? 1.0 : smoothstep(0.0, 0.05, ends));
  }
  // A little noise against bands in the dark
  col += (hash(px + frac(Time)) - 0.5) / 255.0;
  return float4(saturate(col), 1);
}
