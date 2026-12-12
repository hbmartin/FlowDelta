pub mod util;

pub struct Cart {
    total: u32,
}

impl Cart {
    pub fn new() -> Self {
        Cart { total: util::start() }
    }

    pub fn add(&mut self, n: u32) {
        self.total += util::checked(n);
    }
}

pub fn run() -> u32 {
    let mut cart = Cart::new();
    cart.add(2);
    Vec::<u32>::new().len() as u32 + cart.total
}
