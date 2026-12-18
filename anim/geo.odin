// 地球儀の計算(オペレーションスペース): 球の上の点をまとめて回して画面へ写す・大円に近い弧を作る。
//
// 回転は Zig 側で 3x3 の行列にしてから渡す(sin・cos は Zig で 1 回だけ。ここは四則演算と sqrt だけ:
// libm に頼らず wasm32 でもそのままリンクできるように。anim.odin の決まりと同じ)。
// 点は単位球の (x, y, z): x = cos緯度·sin経度、y = sin緯度、z = cos緯度·cos経度。
package anim

import "base:intrinsics"

// n 個の点 pts(x,y,z の並び)を行列 m(行優先 3x3)で回し、画面の (cx + r·x, cy − r·y, z) を out へ。
// z > 0 が手前(見えている側)。
@(export, link_name = "ame_geo_project")
ame_geo_project :: proc "c" (pts: [^]f32, n: i32, m: [^]f32, cx: f32, cy: f32, r: f32, out: [^]f32) {
	for i in 0 ..< n {
		x := pts[i * 3]
		y := pts[i * 3 + 1]
		z := pts[i * 3 + 2]
		rx := m[0] * x + m[1] * y + m[2] * z
		ry := m[3] * x + m[4] * y + m[5] * z
		rz := m[6] * x + m[7] * y + m[8] * z
		out[i * 3] = cx + r * rx
		out[i * 3 + 1] = cy - r * ry
		out[i * 3 + 2] = rz
	}
}

// a から b への弧を n 点(画面の x, y, z)で out へ。途中は直線で結んで球へ押し戻す(nlerp。
// 角度の割り振りは大円と少しずれるが、見た目には分からない)。lift は真ん中の高さ(1 = 地表から半径分)。
// a と b がほぼ反対側(内積 < -0.98)のときは 0 を返す(どの大円か決まらない)。返り値は書いた点の数。
@(export, link_name = "ame_geo_arc")
ame_geo_arc :: proc "c" (a: [^]f32, b: [^]f32, lift: f32, n: i32, m: [^]f32, cx: f32, cy: f32, r: f32, out: [^]f32) -> i32 {
	if n < 2 do return 0
	if a[0] * b[0] + a[1] * b[1] + a[2] * b[2] < -0.98 do return 0
	for k in 0 ..< n {
		s := f32(k) / f32(n - 1)
		px := a[0] + (b[0] - a[0]) * s
		py := a[1] + (b[1] - a[1]) * s
		pz := a[2] + (b[2] - a[2]) * s
		l := intrinsics.sqrt(px * px + py * py + pz * pz)
		if l < 1e-6 do l = 1e-6
		h := (1 + lift * 4 * s * (1 - s)) / l
		px *= h
		py *= h
		pz *= h
		rx := m[0] * px + m[1] * py + m[2] * pz
		ry := m[3] * px + m[4] * py + m[5] * pz
		rz := m[6] * px + m[7] * py + m[8] * pz
		out[k * 3] = cx + r * rx
		out[k * 3 + 1] = cy - r * ry
		out[k * 3 + 2] = rz
	}
	return n
}
