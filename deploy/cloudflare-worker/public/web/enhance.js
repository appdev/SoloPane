// Client-side GPU video enhancement for OpenUU Web Client:
// 1. Clamped Catmull-Rom 4x4 bicubic upscaling (9 bilinear taps, clamped to the nearest 4 texels
//    to eliminate ringing/halos around sharp text).
// 2. Luminance-only adaptive sharpening (AMD FidelityFX CAS style — adapts strength by local
//    contrast and modifies only Y luma so 4:2:0 chroma edges never develop color fringing).
// Runs entirely on GPU via WebGL2; falls back cleanly to 2D canvas if WebGL2 is unavailable.

export const ENHANCE_LEVELS = ["off", "low", "medium", "high"];

// CAS peak values tuned for compressed remote desktop text (more conservative than game CAS).
const PEAK = {
  off: 0,
  low: -0.06,
  medium: -0.1,
  high: -0.14,
};

const VERTEX_SRC = `#version 300 es
void main() {
  vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));
  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
}`;

const UPSCALE_SRC = `#version 300 es
precision highp float;
uniform sampler2D src;
uniform vec2 srcSize;
uniform vec2 ratio;
out vec4 color;
void main() {
  vec2 pos = gl_FragCoord.xy * ratio;
  vec2 t1 = floor(pos - 0.5) + 0.5;
  vec2 f = pos - t1;
  vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
  vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
  vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
  vec2 w3 = f * f * (-0.5 + 0.5 * f);
  vec2 w12 = w1 + w2;
  vec2 t0 = (t1 - 1.0) / srcSize;
  vec2 t3 = (t1 + 2.0) / srcSize;
  vec2 t12 = (t1 + w2 / w12) / srcSize;
  vec3 c =
      (texture(src, vec2(t0.x, t0.y)).rgb * w0.x + texture(src, vec2(t12.x, t0.y)).rgb * w12.x
        + texture(src, vec2(t3.x, t0.y)).rgb * w3.x) * w0.y
    + (texture(src, vec2(t0.x, t12.y)).rgb * w0.x + texture(src, vec2(t12.x, t12.y)).rgb * w12.x
        + texture(src, vec2(t3.x, t12.y)).rgb * w3.x) * w12.y
    + (texture(src, vec2(t0.x, t3.y)).rgb * w0.x + texture(src, vec2(t12.x, t3.y)).rgb * w12.x
        + texture(src, vec2(t3.x, t3.y)).rgb * w3.x) * w3.y;
  ivec2 i = ivec2(floor(t1));
  ivec2 m = ivec2(srcSize) - 1;
  vec3 a = texelFetch(src, clamp(i, ivec2(0), m), 0).rgb;
  vec3 b = texelFetch(src, clamp(i + ivec2(1, 0), ivec2(0), m), 0).rgb;
  vec3 d = texelFetch(src, clamp(i + ivec2(0, 1), ivec2(0), m), 0).rgb;
  vec3 e = texelFetch(src, clamp(i + ivec2(1, 1), ivec2(0), m), 0).rgb;
  color = vec4(clamp(c, min(min(a, b), min(d, e)), max(max(a, b), max(d, e))), 1.0);
}`;

const SHARPEN_SRC = `#version 300 es
precision highp float;
uniform sampler2D img;
uniform float peak;
out vec4 color;
const vec3 Y = vec3(0.2126, 0.7152, 0.0722);
ivec2 m;
float luma(ivec2 p) { return dot(texelFetch(img, clamp(p, ivec2(0), m), 0).rgb, Y); }
void main() {
  ivec2 size = textureSize(img, 0);
  m = size - 1;
  ivec2 p = ivec2(int(gl_FragCoord.x), size.y - 1 - int(gl_FragCoord.y));
  vec3 rgb = texelFetch(img, p, 0).rgb;
  float e = dot(rgb, Y);
  float a = luma(p + ivec2(-1, -1)), b = luma(p + ivec2(0, -1)), c = luma(p + ivec2(1, -1));
  float d = luma(p + ivec2(-1, 0)), f = luma(p + ivec2(1, 0));
  float g = luma(p + ivec2(-1, 1)), h = luma(p + ivec2(0, 1)), i = luma(p + ivec2(1, 1));
  float mn = min(min(min(d, e), min(f, b)), h);
  mn += min(mn, min(min(a, c), min(g, i)));
  float mx = max(max(max(d, e), max(f, b)), h);
  mx += max(mx, max(max(a, c), max(g, i)));
  float amp = sqrt(clamp(min(mn, 2.0 - mx) / max(mx, 1e-5), 0.0, 1.0));
  float w = amp * peak;
  float l = (e + w * (b + d + f + h)) / (1.0 + 4.0 * w);
  color = vec4(clamp(rgb + (l - e), 0.0, 1.0), 1.0);
}`;

function compileProgram(gl, fragmentSrc) {
  const prog = gl.createProgram();
  for (const [type, src] of [
    [gl.VERTEX_SHADER, VERTEX_SRC],
    [gl.FRAGMENT_SHADER, fragmentSrc],
  ]) {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, src);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS) && !gl.isContextLost()) {
      throw new Error(`WebGL2 shader compile failed: ${gl.getShaderInfoLog(shader)}`);
    }
    gl.attachShader(prog, shader);
  }
  gl.linkProgram(prog);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS) && !gl.isContextLost()) {
    throw new Error(`WebGL2 program link failed: ${gl.getProgramInfoLog(prog)}`);
  }
  return prog;
}

function createTex(gl, filter) {
  const tex = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  return tex;
}

class WebGL2Enhancer {
  constructor() {
    this.canvas =
      typeof OffscreenCanvas !== "undefined"
        ? new OffscreenCanvas(16, 16)
        : document.createElement("canvas");
    const gl = this.canvas.getContext("webgl2", {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      premultipliedAlpha: false,
      preserveDrawingBuffer: false,
    });
    if (!gl) throw new Error("WebGL2 unavailable");
    this.gl = gl;
    this.upscale = compileProgram(gl, UPSCALE_SRC);
    this.sharpen = compileProgram(gl, SHARPEN_SRC);
    this.u = {
      src: gl.getUniformLocation(this.upscale, "src"),
      srcSize: gl.getUniformLocation(this.upscale, "srcSize"),
      ratio: gl.getUniformLocation(this.upscale, "ratio"),
      img: gl.getUniformLocation(this.sharpen, "img"),
      peak: gl.getUniformLocation(this.sharpen, "peak"),
    };
    this.srcTex = createTex(gl, gl.LINEAR);
    this.midTex = createTex(gl, gl.NEAREST);
    this.fbo = gl.createFramebuffer();
    this.maxSize = Math.min(
      gl.getParameter(gl.MAX_TEXTURE_SIZE),
      gl.getParameter(gl.MAX_RENDERBUFFER_SIZE)
    );
    this.midW = 0;
    this.midH = 0;
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    gl.bindVertexArray(gl.createVertexArray());
  }

  get lost() {
    return this.gl.isContextLost();
  }

  render(frame, targetW, targetH, level) {
    const gl = this.gl;
    const fw = frame.displayWidth || frame.codedWidth;
    const fh = frame.displayHeight || frame.codedHeight;
    const w = Math.max(fw, Math.round(targetW || fw));
    const h = Math.max(fh, Math.round(targetH || fh));
    if (w > this.maxSize || h > this.maxSize || fw > this.maxSize || fh > this.maxSize) {
      return null;
    }
    if (this.canvas.width !== w || this.canvas.height !== h) {
      this.canvas.width = w;
      this.canvas.height = h;
    }

    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.srcTex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, frame);

    let img = this.srcTex;
    if (w !== fw || h !== fh) {
      if (this.midW !== w || this.midH !== h) {
        gl.bindTexture(gl.TEXTURE_2D, this.midTex);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
        gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo);
        gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, this.midTex, 0);
        this.midW = w;
        this.midH = h;
        gl.bindTexture(gl.TEXTURE_2D, this.srcTex);
      }
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo);
      gl.viewport(0, 0, w, h);
      gl.useProgram(this.upscale);
      gl.uniform1i(this.u.src, 0);
      gl.uniform2f(this.u.srcSize, fw, fh);
      gl.uniform2f(this.u.ratio, fw / w, fh / h);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      img = this.midTex;
    }

    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, w, h);
    gl.bindTexture(gl.TEXTURE_2D, img);
    gl.useProgram(this.sharpen);
    gl.uniform1i(this.u.img, 0);
    gl.uniform1f(this.u.peak, PEAK[level] ?? 0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    if (gl.isContextLost()) throw new Error("WebGL2 context lost");
    return this.canvas;
  }
}

let sharedEnhancer = null;
let enhanceFailures = 0;
const MAX_ENHANCE_FAILURES = 3;

/**
 * Renders `frame` with Clamped Catmull-Rom upscaling + Luma-only CAS sharpening.
 * Returns the enhanced GPU canvas, or `null` when enhancement is off / unavailable.
 */
export function enhanceVideoFrame(frame, targetW, targetH, level) {
  if (!level || level === "off" || enhanceFailures >= MAX_ENHANCE_FAILURES) return null;
  try {
    if (!sharedEnhancer || sharedEnhancer.lost) {
      sharedEnhancer = new WebGL2Enhancer();
    }
    return sharedEnhancer.render(frame, targetW, targetH, level);
  } catch (err) {
    enhanceFailures += 1;
    sharedEnhancer = null;
    console.warn("[OpenUU Enhance] WebGL2 fallback to 2D canvas:", err);
    return null;
  }
}
