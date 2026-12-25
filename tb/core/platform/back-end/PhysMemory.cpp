#include "PhysMemory.h"
#include "config.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/mman.h>
#include <unordered_map>

uint32_t *p_memory = nullptr;

namespace {
uint32_t *g_sdram_memory = nullptr;
std::unordered_map<uint64_t, uint32_t> g_io_words;

void *pmem_mmap_sparse(size_t bytes) {
  int flags = MAP_PRIVATE | MAP_ANONYMOUS;
#ifdef MAP_NORESERVE
  flags |= MAP_NORESERVE;
#endif
  void *p = ::mmap(nullptr, bytes, PROT_READ | PROT_WRITE, flags, -1, 0);
  return (p == MAP_FAILED) ? nullptr : p;
}

[[noreturn]] void pmem_fatal(const char *op, uint64_t addr, uint64_t size) {
  std::fprintf(stderr,
               "[PhysMemory] %s failed: addr=0x%09llx size=%llu\n", op,
               static_cast<unsigned long long>(addr),
               static_cast<unsigned long long>(size));
  std::abort();
}

inline void pmem_require_ready(const char *op) {
  if (p_memory != nullptr && g_sdram_memory != nullptr) {
    return;
  }
  std::fprintf(stderr,
               "[PhysMemory] %s failed: RAM backend not initialized\n", op);
  std::abort();
}
} // namespace

bool pmem_init() {
  if (p_memory != nullptr && g_sdram_memory != nullptr) {
    pmem_clear_all();
    return true;
  }
  p_memory = static_cast<uint32_t *>(pmem_mmap_sparse(RAM_SIZE));
  if (p_memory == nullptr) {
    return false;
  }
  g_sdram_memory = static_cast<uint32_t *>(pmem_mmap_sparse(PMEM_SDRAM_SIZE));
  if (g_sdram_memory == nullptr) {
    ::munmap(p_memory, RAM_SIZE);
    p_memory = nullptr;
    return false;
  }
  g_io_words.clear();
  return true;
}

void pmem_release() {
  if (p_memory != nullptr) {
    ::munmap(p_memory, RAM_SIZE);
    p_memory = nullptr;
  }
  if (g_sdram_memory != nullptr) {
    ::munmap(g_sdram_memory, PMEM_SDRAM_SIZE);
    g_sdram_memory = nullptr;
  }
  g_io_words.clear();
}

void pmem_clear_all() {
  if (p_memory != nullptr) {
#ifdef MADV_DONTNEED
    ::madvise(p_memory, RAM_SIZE, MADV_DONTNEED);
#else
    std::memset(p_memory, 0, RAM_SIZE);
#endif
  }
  if (g_sdram_memory != nullptr) {
#ifdef MADV_DONTNEED
    ::madvise(g_sdram_memory, PMEM_SDRAM_SIZE, MADV_DONTNEED);
#else
    std::memset(g_sdram_memory, 0, PMEM_SDRAM_SIZE);
#endif
  }
  g_io_words.clear();
}

namespace {
bool pmem_range_within(uint64_t paddr, uint64_t size, uint64_t base,
                       uint64_t span) {
  if (size == 0 || paddr < base) {
    return false;
  }
  return paddr <= base + span && size <= (base + span) - paddr;
}

bool pmem_is_ddr_addr(uint64_t paddr, uint64_t size) {
  return pmem_range_within(paddr, size, PMEM_RAM_BASE, RAM_SIZE);
}
} // namespace

bool pmem_is_sdram_addr(uint64_t paddr, uint64_t size) {
  return pmem_range_within(paddr, size, PMEM_SDRAM_BASE, PMEM_SDRAM_SIZE);
}

bool pmem_is_ram_addr(uint64_t paddr, uint64_t size) {
  return pmem_is_sdram_addr(paddr, size) || pmem_is_ddr_addr(paddr, size);
}

uint32_t pmem_read(uint64_t paddr) {
  pmem_require_ready("read");
  const uint64_t word_addr = paddr & ~0x3ull;
  if (pmem_is_sdram_addr(word_addr, 4ull)) {
    return g_sdram_memory[(word_addr - PMEM_SDRAM_BASE) >> 2];
  }
  if (pmem_is_ddr_addr(word_addr, 4ull)) {
    return p_memory[(word_addr - PMEM_RAM_BASE) >> 2];
  }
  auto it = g_io_words.find(word_addr);
  return (it == g_io_words.end()) ? 0u : it->second;
}

void pmem_write(uint64_t paddr, uint32_t data) {
  pmem_require_ready("write");
  const uint64_t word_addr = paddr & ~0x3ull;
  if (pmem_is_sdram_addr(word_addr, 4ull)) {
    g_sdram_memory[(word_addr - PMEM_SDRAM_BASE) >> 2] = data;
    return;
  }
  if (pmem_is_ddr_addr(word_addr, 4ull)) {
    p_memory[(word_addr - PMEM_RAM_BASE) >> 2] = data;
    return;
  }
  if (data == 0u) {
    g_io_words.erase(word_addr);
  } else {
    g_io_words[word_addr] = data;
  }
}

void pmem_memcpy_to_ram(uint64_t ram_paddr, const void *src, size_t len) {
  pmem_require_ready("memcpy_to_ram");
  if (len == 0) {
    return;
  }
  if (!pmem_is_ram_addr(ram_paddr, static_cast<uint64_t>(len))) {
    pmem_fatal("memcpy_to_ram", ram_paddr, len);
  }
  if (pmem_is_sdram_addr(ram_paddr, static_cast<uint64_t>(len))) {
    const size_t off = static_cast<size_t>(ram_paddr - PMEM_SDRAM_BASE);
    std::memcpy(reinterpret_cast<uint8_t *>(g_sdram_memory) + off, src, len);
    return;
  }
  const size_t off = static_cast<size_t>(ram_paddr - PMEM_RAM_BASE);
  std::memcpy(reinterpret_cast<uint8_t *>(p_memory) + off, src, len);
}

void pmem_memcpy_from_ram(void *dst, uint64_t ram_paddr, size_t len) {
  pmem_require_ready("memcpy_from_ram");
  if (len == 0) {
    return;
  }
  if (!pmem_is_ram_addr(ram_paddr, static_cast<uint64_t>(len))) {
    pmem_fatal("memcpy_from_ram", ram_paddr, len);
  }
  if (pmem_is_sdram_addr(ram_paddr, static_cast<uint64_t>(len))) {
    const size_t off = static_cast<size_t>(ram_paddr - PMEM_SDRAM_BASE);
    std::memcpy(dst, reinterpret_cast<const uint8_t *>(g_sdram_memory) + off,
                len);
    return;
  }
  const size_t off = static_cast<size_t>(ram_paddr - PMEM_RAM_BASE);
  std::memcpy(dst, reinterpret_cast<const uint8_t *>(p_memory) + off, len);
}

uint32_t *pmem_ram_ptr() {
  return p_memory;
}

uint32_t *pmem_sdram_ptr() {
  return g_sdram_memory;
}
