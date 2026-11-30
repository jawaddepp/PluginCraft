extern void plugin_craft_install(void);

__attribute__((constructor)) static void load_plugin_craft(void) {
    plugin_craft_install();
}
