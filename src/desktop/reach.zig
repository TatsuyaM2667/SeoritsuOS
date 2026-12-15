// ペン先を届かせる腕の計算(character.zig の penReach)。画面にも OS にも触れない
const std = @import("std");

/// 減衰付きの最小二乗: J d ≈ e を解く(届かない所へも、近い所まで)。λ: 長さの目安
pub fn dls(J: [3][3]f32, e: [3]f32, lam: f32) [3]f32 {
    // (JᵀJ + λ²I) d = Jᵀe
    var A: [3][3]f32 = undefined;
    var b: [3]f32 = undefined;
    for (0..3) |i| {
        b[i] = J[0][i] * e[0] + J[1][i] * e[1] + J[2][i] * e[2];
        for (0..3) |j| A[i][j] = J[0][i] * J[0][j] + J[1][i] * J[1][j] + J[2][i] * J[2][j] + if (i == j) lam * lam else 0;
    }
    const det = A[0][0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1]) - A[0][1] * (A[1][0] * A[2][2] - A[1][2] * A[2][0]) + A[0][2] * (A[1][0] * A[2][1] - A[1][1] * A[2][0]);
    if (@abs(det) < 1e-20) return .{ 0, 0, 0 };
    var d: [3]f32 = undefined;
    for (0..3) |k| {
        var M = A;
        for (0..3) |i| M[i][k] = b[i];
        d[k] = (M[0][0] * (M[1][1] * M[2][2] - M[1][2] * M[2][1]) - M[0][1] * (M[1][0] * M[2][2] - M[1][2] * M[2][0]) + M[0][2] * (M[1][0] * M[2][1] - M[1][1] * M[2][0])) / det;
    }
    return d;
}

test "減衰付きの最小二乗: 解ける式はほぼそのまま、λ が大きいほど小さく" {
    const J = [3][3]f32{ .{ 2, 0, 0 }, .{ 0, 1, 1 }, .{ 0, 0, 3 } };
    const d = dls(J, .{ 2, 3, 6 }, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), d[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), d[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), d[2], 1e-3);
    const big = dls(J, .{ 2, 3, 6 }, 3);
    try std.testing.expect(@abs(big[0]) < 1 and @abs(big[2]) < 2);
}
