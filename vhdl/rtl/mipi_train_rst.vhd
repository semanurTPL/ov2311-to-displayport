-- -----------------------------------------------------------------------------
-- mipi_train_rst
-- MIPI_TRAINING_LITE bloklarinin RESET_N_I sinyali (iki hat icin ortak).
-- Microchip referans tasarimindaki gibi:
--   RESET_N_I = CLK_TRAIN_DONE  AND  (rst_n'in RX_CLK_G ile senkron birakilmis hali)
-- rst_n = 0 iken hemen 0 olur (asenkron), birakilinca 3 rx_clk saati sonra 1 olur.
-- Kamera tarafini (ov2311_mipi_top) tek basina kullanirken bu blogu top'a koyun;
-- ov2311_dp_top kullaniliyorsa onun train_rst_n cikisi ayni isi yapar.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity mipi_train_rst is
    port (
        rx_clk         : in  std_logic;   -- PF_IOD_GENERIC_RX RX_CLK_G
        rst_n          : in  std_logic;   -- sistem reseti (0 = reset)
        clk_train_done : in  std_logic;   -- PF_IOD_GENERIC_RX CLK_TRAIN_DONE
        train_reset_n  : out std_logic    -- -> iki MIPI_TRAINING_LITE'in RESET_N_I'si
    );
end entity;

architecture rtl of mipi_train_rst is
    signal reset_release_chain : std_logic_vector(2 downto 0) := (others => '0');
begin
    process(rx_clk, rst_n) begin
        if rst_n = '0' then
            reset_release_chain <= (others => '0');
        elsif rising_edge(rx_clk) then
            reset_release_chain <= reset_release_chain(1 downto 0) & '1';
        end if;
    end process;
    train_reset_n <= clk_train_done and reset_release_chain(2);
end architecture;
