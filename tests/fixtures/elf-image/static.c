volatile long data_value = 7;
volatile long bss_value;
void _start(void) {
    bss_value = data_value + 1;
    __asm__ volatile("mov $60, %%eax\n xor %%edi, %%edi\n syscall" ::: "rax", "rdi", "memory");
    for (;;) {}
}
