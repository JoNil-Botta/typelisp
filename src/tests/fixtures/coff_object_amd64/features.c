/* Fixture source for src/tests/fixtures/coff_object_amd64 (see README). */
__declspec(thread) int tls_counter = 7;
__declspec(selectany) int selectany_value = 3;
extern int external_value;
int __attribute__((weak)) weak_hook(void) { return 1; }
static int constructed;
static void construct(void) { constructed = 5; }
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) void (*fixture_constructor)(void) = construct;
int a_function_with_a_rather_long_external_name(int (*callback)(int), int value) {
  char buffer[64];
  for (int i = 0; i < 64; i++) buffer[i] = (char)(value + i);
  return callback(buffer[value & 63]) + tls_counter + selectany_value + external_value + constructed + weak_hook();
}
