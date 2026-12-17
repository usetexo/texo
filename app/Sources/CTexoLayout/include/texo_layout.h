#ifndef TEXO_LAYOUT_H
#define TEXO_LAYOUT_H
#include <stddef.h>
#include <stdint.h>
typedef struct TexoLayoutVault TexoLayoutVault;
typedef struct TexoLayoutDirectory TexoLayoutDirectory;
char *texo_layout_call(const uint8_t *input, size_t length);
void texo_layout_free(char *value);
TexoLayoutVault *texo_layout_vault_new(void);
void texo_layout_vault_free(TexoLayoutVault *vault);
char *texo_layout_vault_call(TexoLayoutVault *vault, const uint8_t *input, size_t length);
TexoLayoutDirectory *texo_layout_directory_new(void);
void texo_layout_directory_free(TexoLayoutDirectory *directory);
char *texo_layout_directory_call(TexoLayoutDirectory *directory, const uint8_t *input, size_t length);
#endif
