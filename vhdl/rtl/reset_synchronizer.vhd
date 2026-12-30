-- -----------------------------------------------------------------------------
-- reset_synchronizer
-- Bir saat alani icin reset uretir: asenkron girer, senkron cikar.
--   async_reset = 1 olunca sync_reset hemen 1 olur.
--   async_reset = 0 olunca sync_reset, clk'nin STAGES kenari sonra 0 olur.
-- Her saat alani (clk_50, pix_clk, rx_clk, dpclk) kendi kopyasini kullanir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity reset_synchronizer is
    generic (
        STAGES : natural := 4
    );
    port (
        clk         : in  std_logic;
        async_reset : in  std_logic;   -- aktif yuksek
        sync_reset  : out std_logic    -- aktif yuksek
    );
end entity;

architecture rtl of reset_synchronizer is
    signal reset_chain : std_logic_vector(STAGES - 1 downto 0) := (others => '1');
begin
    process(clk, async_reset)
    begin
        if async_reset = '1' then
            reset_chain <= (others => '1');
        elsif rising_edge(clk) then
            reset_chain <= reset_chain(STAGES - 2 downto 0) & '0';
        end if;
    end process;
    sync_reset <= reset_chain(STAGES - 1);
end architecture;
