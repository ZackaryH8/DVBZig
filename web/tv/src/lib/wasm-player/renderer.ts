/**
 * Draws pictures on a canvas with WebGL, letterboxed to the picture's display
 * aspect ratio, with a per-field motion-adaptive deinterlacer for interlaced
 * broadcast pictures. Two sources: 4:2:0 planes from the WebAssembly MPEG-2
 * decoder (converted with BT.601 limited range here), and VideoFrames from
 * the browser's own H.264 decoder (already RGB).
 *
 * Interlaced frames are shown one field at a time (50 per second for
 * 576i/1080i): the current field's lines are drawn as they are, and each
 * missing line takes the other field's pixel where it sits between its
 * neighbours above and below (no motion: full vertical detail), and their
 * average where it does not (motion: no combing).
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
uniform vec2 u_size;
uniform float u_field;
uniform float u_interlaced;
bool ownField(float line) { return abs(mod(line, 2.0) - u_field) < 0.5; }
`;

const yuvSource = `${precision}
uniform sampler2D u_y;
uniform sampler2D u_cb;
uniform sampler2D u_cr;

float lumaLine(float line) { return texture2D(u_y, vec2(v_uv.x, (line + 0.5) / u_size.y)).r; }
vec2 chromaLine(float line) {
	vec2 at = vec2(v_uv.x, (line + 0.5) / (u_size.y * 0.5));
	return vec2(texture2D(u_cb, at).r, texture2D(u_cr, at).r);
}

void main() {
	float y;
	vec2 c;
	if (u_interlaced < 0.5) {
		y = texture2D(u_y, v_uv).r;
		c = vec2(texture2D(u_cb, v_uv).r, texture2D(u_cr, v_uv).r);
	} else {
		float line = floor(v_uv.y * u_size.y);
		if (ownField(line)) {
			y = lumaLine(line);
		} else {
			float above = lumaLine(line - 1.0);
			float below = lumaLine(line + 1.0);
			float other = lumaLine(line);
			bool still = other >= min(above, below) - 0.025 && other <= max(above, below) + 0.025;
			y = still ? other : 0.5 * (above + below);
		}
		float cline = floor(v_uv.y * u_size.y * 0.5);
		c = ownField(cline) ? chromaLine(cline) : 0.5 * (chromaLine(cline - 1.0) + chromaLine(cline + 1.0));
	}
	float l = 1.164 * (y - 0.0627);
	float cb = c.x - 0.502;
	float cr = c.y - 0.502;
	gl_FragColor = vec4(
		clamp(l + 1.596 * cr, 0.0, 1.0),
		clamp(l - 0.392 * cb - 0.813 * cr, 0.0, 1.0),
		clamp(l + 2.017 * cb, 0.0, 1.0),
		1.0);
}`;

const rgbSource = `${precision}
uniform sampler2D u_rgb;

vec3 rgbLine(float line) { return texture2D(u_rgb, vec2(v_uv.x, (line + 0.5) / u_size.y)).rgb; }
float luma(vec3 c) { return dot(c, vec3(0.299, 0.587, 0.114)); }

void main() {
	if (u_interlaced < 0.5) {
		gl_FragColor = vec4(texture2D(u_rgb, v_uv).rgb, 1.0);
		return;
	}
	float line = floor(v_uv.y * u_size.y);
	if (ownField(line)) {
		gl_FragColor = vec4(rgbLine(line), 1.0);
		return;
	}
	vec3 above = rgbLine(line - 1.0);
	vec3 below = rgbLine(line + 1.0);
	vec3 other = rgbLine(line);
	float a = luma(above);
	float b = luma(below);
	float o = luma(other);
	bool still = o >= min(a, b) - 0.025 && o <= max(a, b) + 0.025;
	gl_FragColor = vec4(still ? other : 0.5 * (above + below), 1.0);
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
	size: WebGLUniformLocation | null;
	field: WebGLUniformLocation | null;
	interlaced: WebGLUniformLocation | null;
}

export class Renderer {
	private gl: WebGLRenderingContext;
	private yuv: Program;
	private rgb: Program;
	private textures: WebGLTexture[] = [];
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

		// Units 0-2: Y, Cb, Cr planes. Unit 3: RGB VideoFrames.
		for (let unit = 0; unit < 4; unit++) {
			const texture = gl.createTexture()!;
			gl.activeTexture(gl.TEXTURE0 + unit);
			gl.bindTexture(gl.TEXTURE_2D, texture);
			gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
			gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
			gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
			gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
			this.textures.push(texture);
		}
		gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);

		this.yuv = this.link(yuvSource, { u_y: 0, u_cb: 1, u_cr: 2 });
		this.rgb = this.link(rgbSource, { u_rgb: 3 });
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
		return {
			program,
			size: gl.getUniformLocation(program, 'u_size'),
			field: gl.getUniformLocation(program, 'u_field'),
			interlaced: gl.getUniformLocation(program, 'u_interlaced'),
		};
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
		const resized = this.mode !== 'yuv' || width !== this.size.width || height !== this.size.height;
		planes.forEach(([offset, w, h], index) => {
			gl.activeTexture(gl.TEXTURE0 + index);
			gl.bindTexture(gl.TEXTURE_2D, this.textures[index]);
			const plane = data.subarray(offset, offset + w * h);
			if (resized) gl.texImage2D(gl.TEXTURE_2D, 0, gl.LUMINANCE, w, h, 0, gl.LUMINANCE, gl.UNSIGNED_BYTE, plane);
			else gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, w, h, gl.LUMINANCE, gl.UNSIGNED_BYTE, plane);
		});
		this.mode = 'yuv';
		this.size = { width, height };
		this.aspect = picture.darNum > 0 && picture.darDen > 0 ? picture.darNum / picture.darDen : width / height;
	}

	/** Upload a VideoFrame from the browser's decoder; `aspect` is its display aspect ratio. */
	uploadFrame(frame: VideoFrame, aspect: number) {
		const gl = this.gl;
		gl.activeTexture(gl.TEXTURE3);
		gl.bindTexture(gl.TEXTURE_2D, this.textures[3]);
		gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, frame);
		this.mode = 'rgb';
		this.size = { width: frame.visibleRect?.width ?? frame.displayWidth, height: frame.visibleRect?.height ?? frame.displayHeight };
		this.aspect = aspect;
	}

	/** Draw the uploaded picture; `field` is 0 (top) or 1 (bottom) for interlaced pictures. */
	draw(interlaced: boolean, field: number) {
		const gl = this.gl;
		this.fitCanvas();
		const cw = this.canvas.width;
		const ch = this.canvas.height;
		gl.viewport(0, 0, cw, ch);
		gl.clearColor(0, 0, 0, 1);
		gl.clear(gl.COLOR_BUFFER_BIT);
		if (this.mode === 'none') return;
		let w = cw;
		let h = Math.round(cw / this.aspect);
		if (h > ch) {
			h = ch;
			w = Math.round(ch * this.aspect);
		}
		gl.viewport(Math.round((cw - w) / 2), Math.round((ch - h) / 2), w, h);
		this.picture = { x: (cw - w) / 2 / cw, y: (ch - h) / 2 / ch, width: w / cw, height: h / ch };
		const p = this.mode === 'yuv' ? this.yuv : this.rgb;
		gl.useProgram(p.program);
		gl.enableVertexAttribArray(0);
		gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
		gl.uniform2f(p.size, this.size.width, this.size.height);
		gl.uniform1f(p.field, field);
		gl.uniform1f(p.interlaced, interlaced ? 1 : 0);
		gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
	}

	/** The picture's area within the canvas, as fractions (for overlays). */
	pictureArea() {
		return this.picture;
	}

	clear() {
		this.mode = 'none';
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
