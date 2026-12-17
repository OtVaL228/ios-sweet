#include <metal_stdlib>
using namespace metal;
// 1024 threads a group: each writes its index, then a threadgroup reduction (shared memory, barriers) of the indices
kernel void cs_big(device uint *out [[buffer(0)]], uint tid [[thread_index_in_threadgroup]], uint gid [[threadgroup_position_in_grid]],
                   uint tpg [[threads_per_threadgroup]]) {
 threadgroup uint sh[1024];
 out[gid * tpg + tid] = tid * 3u + 1u;
 sh[tid] = tid;
 threadgroup_barrier(mem_flags::mem_threadgroup);
 for (uint s = tpg / 2; s > 0; s >>= 1) {
  if (tid < s) sh[tid] += sh[tid + s];
  threadgroup_barrier(mem_flags::mem_threadgroup);
 }
 if (tid == 0) out[8192 + gid] = sh[0];   // up to 64 groups
}
