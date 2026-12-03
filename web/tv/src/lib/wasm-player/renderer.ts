/**
 * Draws pictures on a canvas with WebGL, letterboxed to the picture's display
 * aspect ratio. Two sources: 4:2:0 planes from the WebAssembly MPEG-2
 * decoder (converted with BT.601 limited range here), and VideoFrames from
 * the browser's own H.264 decoder (already RGB).
 *
 * Two passes. The first renders the picture at its own size into an
 * offscreen texture, so every output pixel is exactly one source pixel; that
 * is where interlaced pictures are deinterlaced. The second scales that
 * texture onto the canvas with a Catmull-Rom filter (or a 2x2 box when
 * shrinking below half size), so resizing never point-samples lines.
 *
 * Interlaced frames are shown one field at a time (50 per second for
 * 576i/1080i): the current field's lines are drawn as they are. Each missing
 * line takes the other field's pixel (full vertical detail) when either
 *  - it sits between its neighbours above and below, so weaving cannot comb,
 *  - or nothing moved there since the previous frame, judged on the other
 *    field's pixel and its neighbours in this field;
 * and an edge-directed interpolation of this field's lines when it moved.
 * Which pictures are interlaced comes from H.264 pic_struct (h264.zig): 0 is
 * a progressive frame and is drawn whole; 1/2 (PAFF field pairs, BBC Two)
 * and 3/4 (MBAFF frames, BBC One) are shown as fields. Within an interlaced
 * picture the weave-or-interpolate choice is made per pixel.
 */

const vertexSource = `
attribute vec2 a_pos;
varying vec2 v_uv;
void main() {
	v_uv = vec2(a_pos.x * 0.5 + 0.5, 0.5 - a_pos.y * 0.5);
	gl_Position = vec4(a_pos, 0.0, 1.0);
}`;

const precision = `
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 v_uv;
`;

/** Shared deinterlacer; the including shader defines cur() and prv(). */
const deinterlaceSource = `
uniform float u_field;
uniform float u_interlaced;
uniform float u_hasPrev;

float luma(vec3 c) { return dot(c, vec3(0.299, 0.587, 0.114)); }

void main() {
	float line = floor(v_uv.y * u_size.y);
	vec3 o = cur(0.0, line);
	if (u_interlaced < 0.5 || abs(mod(line, 2.0) - u_field) < 0.5) {
		gl_FragColor = vec4(o, 1.0);
		return;
	}
	vec3 a = cur(0.0, line - 1.0);
	vec3 b = cur(0.0, line + 1.0);
	float ya = luma(a);
	float yb = luma(b);
	float yo = luma(o);
	if (yo >= min(ya, yb) - 0.025 && yo <= max(ya, yb) + 0.025) {
		gl_FragColor = vec4(o, 1.0);
		return;
	}
	float motion = 1.0;
	if (u_hasPrev > 0.5) {
		motion = max(abs(yo - luma(prv(0.0, line))),
			max(abs(ya - luma(prv(0.0, line - 1.0))), abs(yb - luma(prv(0.0, line + 1.0)))));
		if (motion < 0.03) {
			motion = max(motion, max(
				abs(luma(cur(-1.0, line)) - luma(prv(-1.0, line))),
				abs(luma(cur(1.0, line)) - luma(prv(1.0, line)))));
		}
	}
	if (motion < 0.03) {
		gl_FragColor = vec4(o, 1.0);
		return;
	}
	// Edge-directed line average: follow a diagonal when it matches clearly
	// better than straight up and down, so slanted edges stay smooth.
	vec3 spatial = 0.5 * (a + b);
	float dv = abs(ya - yb);
	vec3 al = cur(-1.0, line - 1.0);
	vec3 ar = cur(1.0, line - 1.0);
	vec3 bl = cur(-1.0, line + 1.0);
	vec3 br = cur(1.0, line + 1.0);
	float d1 = abs(luma(al) - luma(br));
	float d2 = abs(luma(ar) - luma(bl));
	if (d1 + 0.02 < dv && d1 <= d2) spatial = 0.5 * (al + br);
	else if (d2 + 0.02 < dv) spatial = 0.5 * (ar + bl);
	gl_FragColor = vec4(mix(o, spatial, smoothstep(0.03, 0.08, motion)), 1.0);
}`;

const yuvSource = `${precision}
uniform vec2 u_size;
uniform float u_interlacedChroma;
uniform sampler2D u_y0;
uniform sampler2D u_cb0;
uniform sampler2D u_cr0;
uniform sampler2D u_y1;
uniform sampler2D u_cb1;
uniform sampler2D u_cr1;

vec3 toRgb(float y, float cb, float cr) {
	float l = 1.164 * (y - 0.0627);
	cb -= 0.502;
	cr -= 0.502;
	return clamp(vec3(l + 1.596 * cr, l - 0.392 * cb - 0.813 * cr, l + 2.017 * cb), 0.0, 1.0);
}
// Interlaced 4:2:0 keeps each field's chroma on that field's own chroma
// rows (frame rows f, f+2, ...): interpolate between those, never across
// fields. Progressive pictures interpolate the chroma plane as it is.
vec2 chroma(sampler2D cb, sampler2D cr, float x, float line) {
	if (u_interlacedChroma < 0.5) {
		vec2 at = vec2(x, (line + 0.5) / u_size.y);
		return vec2(texture2D(cb, at).r, texture2D(cr, at).r);
	}
	float f = mod(line, 2.0);
	float pos = floor(line * 0.5) * 0.5 - 0.25; // in this field's chroma rows
	float row = floor(pos);
	float t = pos - row;
	float rows = u_size.y * 0.5;
	vec2 at0 = vec2(x, (2.0 * row + f + 0.5) / rows);
	vec2 at1 = vec2(x, (2.0 * row + 2.0 + f + 0.5) / rows);
	return mix(vec2(texture2D(cb, at0).r, texture2D(cr, at0).r), vec2(texture2D(cb, at1).r, texture2D(cr, at1).r), t);
}
vec3 cur(float dx, float line) {
	float x = v_uv.x + dx / u_size.x;
	vec2 c = chroma(u_cb0, u_cr0, x, line);
	return toRgb(texture2D(u_y0, vec2(x, (line + 0.5) / u_size.y)).r, c.x, c.y);
}
vec3 prv(float dx, float line) {
	float x = v_uv.x + dx / u_size.x;
	vec2 c = chroma(u_cb1, u_cr1, x, line);
	return toRgb(texture2D(u_y1, vec2(x, (line + 0.5) / u_size.y)).r, c.x, c.y);
}
${deinterlaceSource}`;

const rgbSource = `${precision}
uniform vec2 u_size;
uniform sampler2D u_rgb0;
uniform sampler2D u_rgb1;

vec3 cur(float dx, float line) { return texture2D(u_rgb0, vec2(v_uv.x + dx / u_size.x, (line + 0.5) / u_size.y)).rgb; }
vec3 prv(float dx, float line) { return texture2D(u_rgb1, vec2(v_uv.x + dx / u_size.x, (line + 0.5) / u_size.y)).rgb; }
${deinterlaceSource}`;

/** Second pass: scale the first pass's texture (stored bottom-up) onto the canvas. */
const scaleSource = `${precision}
uniform sampler2D u_src;
uniform vec2 u_size;
uniform vec2 u_shrink;

vec3 at(vec2 uv) { return texture2D(u_src, uv).rgb; }

// Catmull-Rom in 9 bilinear taps.
vec3 catmullRom(vec2 uv) {
	vec2 pos = uv * u_size;
	vec2 p1 = floor(pos - 0.5) + 0.5;
	vec2 f = pos - p1;
	vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
	vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
	vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
	vec2 w3 = f * f * (-0.5 + 0.5 * f);
	vec2 w12 = w1 + w2;
	vec2 t0 = (p1 - 1.0) / u_size;
	vec2 t3 = (p1 + 2.0) / u_size;
	vec2 t12 = (p1 + w2 / w12) / u_size;
	vec3 c = vec3(0.0);
	c += at(vec2(t0.x, t0.y)) * w0.x * w0.y;
	c += at(vec2(t12.x, t0.y)) * w12.x * w0.y;
	c += at(vec2(t3.x, t0.y)) * w3.x * w0.y;
	c += at(vec2(t0.x, t12.y)) * w0.x * w12.y;
	c += at(vec2(t12.x, t12.y)) * w12.x * w12.y;
	c += at(vec2(t3.x, t12.y)) * w3.x * w12.y;
	c += at(vec2(t0.x, t3.y)) * w0.x * w3.y;
	c += at(vec2(t12.x, t3.y)) * w12.x * w3.y;
	c += at(vec2(t3.x, t3.y)) * w3.x * w3.y;
	return clamp(c, 0.0, 1.0);
}

void main() {
	vec2 uv = vec2(v_uv.x, 1.0 - v_uv.y);
	if (u_shrink.x > 0.0 || u_shrink.y > 0.0) {
		// Shrinking: average four bilinear taps spread over the output pixel.
		vec2 d = u_shrink * 0.25;
		gl_FragColor = vec4(0.25 * (at(uv + vec2(-d.x, -d.y)) + at(uv + vec2(d.x, -d.y)) + at(uv + vec2(-d.x, d.y)) + at(uv + vec2(d.x, d.y))), 1.0);
	} else {
		gl_FragColor = vec4(catmullRom(uv), 1.0);
	}
}`;

export interface Picture {
	data: Uint8Array;
	width: number;
	height: number;
	darNum: number;
	darDen: number;
}

interface Program {
	program: WebGLProgram;
	uniforms: Record<string, WebGLUniformLocation | null>;
}

export class Renderer {
	private gl: WebGLRenderingContext;
	private yuv: Program;
	private rgb: Program;
	private scale: Program;
	/** Two sets (current and previous picture) of Y, Cb, Cr planes. */
	private yuvTextures: WebGLTexture[][];
	private yuvSizes = [
		{ width: 0, height: 0 },
		{ width: 0, height: 0 },
	];
	private rgbTextures: WebGLTexture[];
	/** Which of the two sets holds the current picture. */
	private current = 0;
	private hasPrevious = false;
	private uploads = 0;
	private target: { texture: WebGLTexture; framebuffer: WebGLFramebuffer; width: number; height: number } | null = null;
	/** What the offscreen texture currently holds, to skip redundant first passes. */
	private rendered = '';
	private mode: 'none' | 'yuv' | 'rgb' = 'none';
	private size = { width: 0, height: 0 };
	private aspect = 16 / 9;
	/** Where the picture was last drawn, as fractions of the canvas. */
	private picture = { x: 0, y: 0, width: 1, height: 1 };

	constructor(private canvas: HTMLCanvasElement) {
		const gl = canvas.getContext('webgl', { alpha: false, antialias: false, depth: false, preserveDrawingBuffer: false });
		if (!gl) throw new Error('WebGL is not available');
		this.gl = gl;

		const quad = gl.createBuffer();
		gl.bindBuffer(gl.ARRAY_BUFFER, quad);
		gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
		gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);

		this.yuvTextures = [0, 1].map(() => [0, 1, 2].map(() => this.texture()));
		this.rgbTextures = [this.texture(), this.texture()];

		this.yuv = this.link(yuvSource, { u_y0: 0, u_cb0: 1, u_cr0: 2, u_y1: 3, u_cb1: 4, u_cr1: 5 });
		this.rgb = this.link(rgbSource, { u_rgb0: 0, u_rgb1: 1 });
		this.scale = this.link(scaleSource, { u_src: 0 });
	}

	private texture(): WebGLTexture {
		const gl = this.gl;
		const texture = gl.createTexture()!;
		gl.bindTexture(gl.TEXTURE_2D, texture);
		gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
		gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
		gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
		gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
		return texture;
	}

	private link(fragment: string, samplers: Record<string, number>): Program {
		const gl = this.gl;
		const compile = (type: number, source: string) => {
			const shader = gl.createShader(type)!;
			gl.shaderSource(shader, source);
			gl.compileShader(shader);
			if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(`shader: ${gl.getShaderInfoLog(shader)}`);
			return shader;
		};
		const program = gl.createProgram()!;
		gl.attachShader(program, compile(gl.VERTEX_SHADER, vertexSource));
		gl.attachShader(program, compile(gl.FRAGMENT_SHADER, fragment));
		gl.bindAttribLocation(program, 0, 'a_pos');
		gl.linkProgram(program);
		if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(`program: ${gl.getProgramInfoLog(program)}`);
		gl.useProgram(program);
		for (const [name, unit] of Object.entries(samplers)) gl.uniform1i(gl.getUniformLocation(program, name), unit);
		const uniforms: Program['uniforms'] = {};
		for (const name of ['u_size', 'u_field', 'u_interlaced', 'u_hasPrev', 'u_interlacedChroma', 'u_shrink']) {
			uniforms[name] = gl.getUniformLocation(program, name);
		}
		return { program, uniforms };
	}

	/** Upload decoded 4:2:0 planes. */
	upload(picture: Picture) {
		const gl = this.gl;
		const { width, height, data } = picture;
		const cw = width >> 1;
		const ch = height >> 1;
		const planes: [number, number, number][] = [
			[0, width, height],
			[width * height, cw, ch],
			[width * height + cw * ch, cw, ch],
		];
		const set = this.mode === 'yuv' ? 1 - this.current : this.current;
		const known = this.yuvSizes[set];
		const resized = known.width !== width || known.height !== height;
		planes.forEach(([offset, w, h], index) => {
			gl.activeTexture(gl.TEXTURE0);
			gl.bindTexture(gl.TEXTURE_2D, this.yuvTextures[set][index]);
			const plane = data.subarray(offset, offset + w * h);
			if (resized) gl.texImage2D(gl.TEXTURE_2D, 0, gl.LUMINANCE, w, h, 0, gl.LUMINANCE, gl.UNSIGNED_BYTE, plane);
			else gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, w, h, gl.LUMINANCE, gl.UNSIGNED_BYTE, plane);
		});
		this.yuvSizes[set] = { width, height };
		this.advance('yuv', set, width, height);
		this.aspect = picture.darNum > 0 && picture.darDen > 0 ? picture.darNum / picture.darDen : width / height;
	}

	/** Upload a VideoFrame from the browser's decoder; `aspect` is its display aspect ratio. */
	uploadFrame(frame: VideoFrame, aspect: number) {
		const gl = this.gl;
		const set = this.mode === 'rgb' ? 1 - this.current : this.current;
		gl.activeTexture(gl.TEXTURE0);
		gl.bindTexture(gl.TEXTURE_2D, this.rgbTextures[set]);
		gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, frame);
		this.advance('rgb', set, frame.visibleRect?.width ?? frame.displayWidth, frame.visibleRect?.height ?? frame.displayHeight);
		this.aspect = aspect;
	}

	private advance(mode: 'yuv' | 'rgb', set: number, width: number, height: number) {
		this.hasPrevious = this.mode === mode && set !== this.current && width === this.size.width && height === this.size.height;
		this.mode = mode;
		this.current = set;
		this.size = { width, height };
		this.uploads += 1;
	}

	/** Draw the uploaded picture; `field` is 0 (top) or 1 (bottom) for interlaced pictures. */
	draw(interlaced: boolean, field: number) {
		const gl = this.gl;
		this.fitCanvas();
		const cw = this.canvas.width;
		const ch = this.canvas.height;
		if (this.mode !== 'none') this.firstPass(interlaced, field);

		gl.bindFramebuffer(gl.FRAMEBUFFER, null);
		gl.viewport(0, 0, cw, ch);
		gl.clearColor(0, 0, 0, 1);
		gl.clear(gl.COLOR_BUFFER_BIT);
		if (this.mode === 'none' || !this.target) return;
		let w = cw;
		let h = Math.round(cw / this.aspect);
		if (h > ch) {
			h = ch;
			w = Math.round(ch * this.aspect);
		}
		gl.viewport(Math.round((cw - w) / 2), Math.round((ch - h) / 2), w, h);
		this.picture = { x: (cw - w) / 2 / cw, y: (ch - h) / 2 / ch, width: w / cw, height: h / ch };

		const { width, height } = this.size;
		const p = this.scale;
		gl.useProgram(p.program);
		gl.activeTexture(gl.TEXTURE0);
		gl.bindTexture(gl.TEXTURE_2D, this.target.texture);
		gl.uniform2f(p.uniforms.u_size, width, height);
		// Catmull-Rom down to half size (it beat a box filter against ffmpeg's
		// Lanczos at 1080 -> 720); below that, per axis, a 2x2 box over each
		// output pixel (its texture-space size) so the mini TV doesn't alias.
		gl.uniform2f(p.uniforms.u_shrink, w * 2 < width ? 1 / w : 0, h * 2 < height ? 1 / h : 0);
		this.quad();
	}

	/** Render the current picture (deinterlaced field) at its own size offscreen. */
	private firstPass(interlaced: boolean, field: number) {
		const gl = this.gl;
		const { width, height } = this.size;
		if (!this.target || this.target.width !== width || this.target.height !== height) this.allocateTarget(width, height);
		const key = `${this.uploads}:${interlaced ? field : -1}`;
		if (key === this.rendered) return;
		this.rendered = key;

		gl.bindFramebuffer(gl.FRAMEBUFFER, this.target!.framebuffer);
		gl.viewport(0, 0, width, height);
		const p = this.mode === 'yuv' ? this.yuv : this.rgb;
		gl.useProgram(p.program);
		const previous = this.hasPrevious ? 1 - this.current : this.current;
		if (this.mode === 'yuv') {
			for (let plane = 0; plane < 3; plane++) {
				gl.activeTexture(gl.TEXTURE0 + plane);
				gl.bindTexture(gl.TEXTURE_2D, this.yuvTextures[this.current][plane]);
				gl.activeTexture(gl.TEXTURE3 + plane);
				gl.bindTexture(gl.TEXTURE_2D, this.yuvTextures[previous][plane]);
			}
			gl.uniform1f(p.uniforms.u_interlacedChroma, interlaced ? 1 : 0);
		} else {
			gl.activeTexture(gl.TEXTURE0);
			gl.bindTexture(gl.TEXTURE_2D, this.rgbTextures[this.current]);
			gl.activeTexture(gl.TEXTURE1);
			gl.bindTexture(gl.TEXTURE_2D, this.rgbTextures[previous]);
		}
		gl.uniform2f(p.uniforms.u_size, width, height);
		gl.uniform1f(p.uniforms.u_field, field);
		gl.uniform1f(p.uniforms.u_interlaced, interlaced ? 1 : 0);
		gl.uniform1f(p.uniforms.u_hasPrev, this.hasPrevious ? 1 : 0);
		this.quad();
	}

	private allocateTarget(width: number, height: number) {
		const gl = this.gl;
		if (this.target) {
			gl.deleteFramebuffer(this.target.framebuffer);
			gl.deleteTexture(this.target.texture);
		}
		const texture = this.texture();
		gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
		const framebuffer = gl.createFramebuffer()!;
		gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
		gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, texture, 0);
		this.target = { texture, framebuffer, width, height };
		this.rendered = '';
	}

	private quad() {
		const gl = this.gl;
		gl.enableVertexAttribArray(0);
		gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
		gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
	}

	/** The picture's area within the canvas, as fractions (for overlays). */
	pictureArea() {
		return this.picture;
	}

	clear() {
		this.mode = 'none';
		this.hasPrevious = false;
		this.rendered = '';
		this.draw(false, 0);
	}

	private fitCanvas() {
		const ratio = Math.min(window.devicePixelRatio || 1, 2);
		const width = Math.max(1, Math.round(this.canvas.clientWidth * ratio));
		const height = Math.max(1, Math.round(this.canvas.clientHeight * ratio));
		if (this.canvas.width !== width || this.canvas.height !== height) {
			this.canvas.width = width;
			this.canvas.height = height;
		}
	}
}
