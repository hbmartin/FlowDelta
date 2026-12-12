pub fn remaining(used: u32, limit: u32) -> u32 {
    if limit < used {
        return 0;
    }
    let left = limit - used;
    left
}
