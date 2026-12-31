import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";
// "demo" builds one self-contained page with sample data and no server.
export default defineConfig(({ mode }) => ({ base: "./", plugins: [react(), ...(mode === "demo" ? [viteSingleFile()] : [])], build: { outDir: mode === "demo" ? "dist-demo" : "dist" } }));
