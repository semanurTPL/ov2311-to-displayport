-- -----------------------------------------------------------------------------
-- signal_synchronizer
-- Baska bir saat alanindan (ya da pinden) gelen tek bitlik yavas sinyali
-- clk alanina alir (STAGES flop zinciri, metastabiliteye karsi).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;

entity signal_synchronizer is
    generic (
        STAGES : natural := 2
    );
    port (
        clk         : in  std_logic;
        async_input : in  std_logic;
        sync_output : out std_logic
    );
end entity;

architecture rtl of signal_synchronizer is
    signal sync_chain : std_logic_vector(STAGES - 1 downto 0) := (others => '0');
begin
    process(clk)
    begin
        if rising_edge(clk) then
            sync_chain <= sync_chain(STAGES - 2 downto 0) & async_input;
        end if;
    end process;
    sync_output <= sync_chain(STAGES - 1);
end architecture;
