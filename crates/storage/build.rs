fn main() {
    // sqlx::migrate! must be re-expanded when a new migration file is added,
    // including warm worktree builds with unchanged Rust source.
    println!("cargo:rerun-if-changed=../../migrations");
}
