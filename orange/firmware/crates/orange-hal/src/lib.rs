#![no_std]
//! Hardware Abstraction Layer (HAL) for BEST1700 on RayNeo iO.

pub mod clock;
pub mod gpio;
pub mod i2c;
pub mod ispi;
pub mod mic;
pub mod mic_dma;
pub mod mic_stream;
pub mod probe;
pub mod psram;
pub mod silicon;
pub mod time;
pub mod uart;
pub mod uart2;

/// Initialize core HAL subsystems (UART0, Embassy time driver on fastTimer1, GPIO router).
pub fn init() {
    uart::init();
    time::init();
    gpio::init_router();
}
