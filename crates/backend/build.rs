fn main() {
    // Keep the startup migrator current when only the migration directory changes.
    println!("cargo:rerun-if-changed=../../migrations");
}
