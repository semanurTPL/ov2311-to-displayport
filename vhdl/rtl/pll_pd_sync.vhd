-- -----------------------------------------------------------------------------
-- pll_pd_sync
-- PF_CCC'nin PLL_POWERDOWN_N_0 girisi icin senkronizer.
-- device_init_done = 0 iken cikis hemen 0 (PLL kapali); 1 olunca cikis 2 clk
-- kenari sonra, clk ile senkron olarak 1 olur (PLL calisir).
--   clk              <- PF_CCC REF_CLK_0 ile ayni 50 MHz saat
--   device_init_done <- PF_INIT_MONITOR DEVICE_INIT_DONE
--   pll_powerdown_n  -> PF_CCC PLL_POWERDOWN_N_0
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity pll_pd_sync is
    port (
        clk              : in  std_logic;
        device_init_done : in  std_logic;
        pll_powerdown_n  : out std_logic
    );
end entity;

architecture rtl of pll_pd_sync is
    signal powerdown_release_chain : std_logic_vector(1 downto 0) := "00";
begin
    process(clk, device_init_done)
    begin
        if device_init_done = '0' then
            powerdown_release_chain <= "00";
        elsif rising_edge(clk) then
            powerdown_release_chain <= powerdown_release_chain(0) & '1';
        end if;
    end process;
    pll_powerdown_n <= powerdown_release_chain(1);
end architecture;
