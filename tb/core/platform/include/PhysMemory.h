#pragma once

#include <cstddef>
#include <cstdint>

// ============================================================
// 物理内存统一接口
//
// 约定地址空间：
// - SDRAM: [0x40000000, 0x50000000) 独立连续存储
// - DDR: [0x80000000, 2^PA_BITS) 稀疏按需映射连续存储 (62 GiB under PA36)
// - IO : 其余物理地址，离散字存储（按 word 对齐）
//
// p_memory 指向 RAM 窗口基址（对应物理地址 0x8000_0000）。
// 代码应优先使用 pmem_read / pmem_write，而非直接 p_memory[] 下标。
// ============================================================

constexpr uint64_t PMEM_SDRAM_BASE = 0x40000000ull;
constexpr uint64_t PMEM_SDRAM_SIZE = 0x10000000ull;
constexpr uint64_t PMEM_RAM_BASE = 0x80000000ull;

extern uint32_t *p_memory;

bool pmem_init();
void pmem_release();
void pmem_clear_all();

bool pmem_is_ram_addr(uint64_t paddr, uint64_t size = 4ull);
bool pmem_is_sdram_addr(uint64_t paddr, uint64_t size = 4ull);
uint32_t pmem_read(uint64_t paddr);
void pmem_write(uint64_t paddr, uint32_t data);

// 批量 RAM 拷贝接口，paddr 必须落在 RAM 窗口内。
void pmem_memcpy_to_ram(uint64_t ram_paddr, const void *src, size_t len);
void pmem_memcpy_from_ram(void *dst, uint64_t ram_paddr, size_t len);

// 返回 RAM 基址指针（对应物理地址 PMEM_RAM_BASE）。
uint32_t *pmem_ram_ptr();
uint32_t *pmem_sdram_ptr();
