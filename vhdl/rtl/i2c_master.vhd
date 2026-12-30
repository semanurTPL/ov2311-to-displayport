--------------------------------------------------------------------------------
--
--   FileName : i2c_master.vhd
--   Type     : Generic I2C-bus master, single file, no package needed
--              (VHDL-93, synthesizable)
--   Reference: NXP UM10204 "I2C-bus specification and user manual", Rev.7.0
--              Table 11 (timing), 3.1.11 (10-bit), 3.1.16 (bus clear)
--
--   Features
--     * Standard-mode (100 kHz) and Fast-mode (400 kHz)  -> generic bus_clk
--     * valid/ready transaction interface: one command describes a complete
--       transfer, write / read bytes are streamed with valid/ready
--     * 7-bit and 10-bit addressing, write, read, combined write-then-read
--       with repeated START, 10-bit read with Sr + 11110xx R short form
--       (UM10204 3.1.11 / Figure 16), address probe (0 / 0 bytes)
--     * Clock stretching / synchronization: every SCL HIGH time is counted
--       only after SCL is really seen HIGH on the bus
--     * Back-pressure: if the user is late with wd_data or does not take
--       rd_data, the master holds SCL LOW (legal master clock stretching)
--     * 2-FF synchronizer + 50 ns spike filter on SCL/SDA inputs (tSP)
--     * Timeouts - no state can wait forever:
--         - SCL not released by a slave (stretching > tmo_us)
--         - SDA stuck LOW (bus not free before START / after STOP)
--         - user does not supply wd_data / take rd_data within tmo_us
--     * Bus clear (UM10204 3.1.16): up to 9 SCL pulses until SDA is
--       released, then STOP. If SCL cannot be released the transaction ends
--       with status "11" - the master never hangs.
--
--   Handshake (AXI-Stream style, same rule for cmd / wd / rd):
--     a transfer happens on the rising clk edge where valid = ready = '1';
--     once valid is '1' it (and the payload) must stay until accepted.
--
--   Transaction
--     1. cmd : cmd_valid/cmd_ready   cmd_addr, cmd_ten, cmd_wr_len, cmd_rd_len
--     2. wd  : wd_valid /wd_ready    exactly cmd_wr_len bytes
--     3. rd  : rd_valid /rd_ready    exactly cmd_rd_len bytes
--     4. end : done = '1' for one clk, status valid with done
--
--     wr_len>0, rd_len=0 : S addr+W wdata..                          P
--     wr_len>0, rd_len>0 : S addr+W wdata.. Sr addr+R rdata..(NACK)  P
--     wr_len=0, rd_len>0 : S addr+R rdata..(NACK last)               P
--     wr_len=0, rd_len=0 : S addr+W                                  P (probe)
--     On an error the transfer is closed early: remaining wd bytes are not
--     requested, remaining rd bytes are not delivered.
--
--   status (valid with done)
--     "00" OK        transfer completed
--     "01" NACK      address or data byte not acknowledged, STOP sent
--     "10" TIMEOUT   a timeout occurred, bus was cleared and released
--     "11" BUS_STUCK bus clear failed (SCL/SDA held LOW by hardware)
--
--   Timing generated on the bus (ideal edges, input_clk = 50 MHz, ns):
--                         Std-mode (100k)   Fast-mode (400k)   Table 11
--     tLOW                     5300              1600          >= 4700 / 1300
--     tHIGH                    4720               920          >= 4000 /  600
--     1/fSCL                  10020              2520          >=10000 / 2500
--     tHD;STA                  4700               900          >= 4000 /  600
--     tSU;STA                  5320               920          >= 4700 /  600
--     tSU;STO                  4720               920          >= 4000 /  600
--     tBUF                    >5300             >1600          >= 4700 / 1300
--     tHD;DAT                   300               300          0 .. tVD;DAT(max)-tr
--     tSU;DAT                  5000              1300          >=  250 /  100
--------------------------------------------------------------------------------

LIBRARY ieee;
USE ieee.std_logic_1164.ALL;
USE ieee.numeric_std.ALL;

ENTITY i2c_master IS
  GENERIC(
    input_clk : INTEGER := 50_000_000;   -- system clock in Hz (10..400 MHz)
    bus_clk   : INTEGER := 400_000;      -- 100_000 (Sm) or 400_000 (Fm)
    tmo_us    : NATURAL := 25_000);      -- max. wait in any state, us (SMBus tTIMEOUT = 25 ms)
  PORT(
    clk        : IN    STD_LOGIC;                     -- system clock
    reset_n    : IN    STD_LOGIC;                     -- active low reset
    -- command
    cmd_valid  : IN    STD_LOGIC;
    cmd_ready  : OUT   STD_LOGIC;
    cmd_addr   : IN    STD_LOGIC_VECTOR(9 DOWNTO 0);  -- slave address (7-bit: 6..0)
    cmd_ten    : IN    STD_LOGIC;                     -- '1' = 10-bit address
    cmd_wr_len : IN    STD_LOGIC_VECTOR(7 DOWNTO 0);  -- bytes to write
    cmd_rd_len : IN    STD_LOGIC_VECTOR(7 DOWNTO 0);  -- bytes to read
    -- write data stream
    wd_valid   : IN    STD_LOGIC;
    wd_ready   : OUT   STD_LOGIC;
    wd_data    : IN    STD_LOGIC_VECTOR(7 DOWNTO 0);
    -- read data stream
    rd_valid   : OUT   STD_LOGIC;
    rd_ready   : IN    STD_LOGIC;
    rd_data    : OUT   STD_LOGIC_VECTOR(7 DOWNTO 0);
    -- end of transaction
    done       : OUT   STD_LOGIC;                     -- 1 clk pulse
    status     : OUT   STD_LOGIC_VECTOR(1 DOWNTO 0);  -- valid with done
    -- bus
    sda        : INOUT STD_LOGIC;                     -- serial data  (open drain)
    scl        : INOUT STD_LOGIC);                    -- serial clock (open drain)
END i2c_master;

ARCHITECTURE rtl OF i2c_master IS

  ------------------------------------------------------------------------------
  -- status codes
  ------------------------------------------------------------------------------
  CONSTANT S_OK        : STD_LOGIC_VECTOR(1 DOWNTO 0) := "00";
  CONSTANT S_NACK      : STD_LOGIC_VECTOR(1 DOWNTO 0) := "01";
  CONSTANT S_TIMEOUT   : STD_LOGIC_VECTOR(1 DOWNTO 0) := "10";
  CONSTANT S_BUS_STUCK : STD_LOGIC_VECTOR(1 DOWNTO 0) := "11";

  ------------------------------------------------------------------------------
  -- timing constants (UM10204 Table 11 + margin)
  ------------------------------------------------------------------------------
  CONSTANT FAST : BOOLEAN := (bus_clk = 400_000);

  FUNCTION sel(c : BOOLEAN; a, b : NATURAL) RETURN NATURAL IS
  BEGIN
    IF c THEN RETURN a; ELSE RETURN b; END IF;
  END FUNCTION;

  -- ceil(ns * input_clk / 1e9), integer only (no overflow up to 400 MHz)
  FUNCTION cyc(ns : NATURAL) RETURN NATURAL IS
    CONSTANT clk_khz : NATURAL := (input_clk + 999) / 1000;
    VARIABLE v       : NATURAL;
  BEGIN
    v := (ns * clk_khz + 999_999) / 1_000_000;
    IF v < 1 THEN v := 1; END IF;
    RETURN v;
  END FUNCTION;

  --                                     Fm     Sm
  CONSTANT T_LOW_NS    : NATURAL := sel(FAST, 1600, 5300);
  CONSTANT T_HIGH_NS   : NATURAL := sel(FAST,  900, 4700);
  CONSTANT T_HDSTA_NS  : NATURAL := sel(FAST,  900, 4700);
  CONSTANT T_SUSTA_NS  : NATURAL := sel(FAST,  900, 5300);
  CONSTANT T_SUSTO_NS  : NATURAL := sel(FAST,  900, 4700);
  CONSTANT T_BUF_NS    : NATURAL := sel(FAST, 1600, 5300);
  CONSTANT T_HDDAT_NS  : NATURAL := 300;   -- SDA change after SCL low
  CONSTANT T_SP_NS     : NATURAL := 50;    -- spike suppression (tSP)

  CONSTANT C_FILT  : NATURAL := cyc(T_SP_NS);
  -- clocks from releasing SCL until the FSM sees it HIGH = 3 + C_FILT
  -- (sync 2 + filter + FSM); one clock is kept as margin.
  CONSTANT C_LAT   : NATURAL := 2 + C_FILT;

  CONSTANT C_LOW   : NATURAL := cyc(T_LOW_NS);
  CONSTANT C_HDDAT : NATURAL := cyc(T_HDDAT_NS);
  CONSTANT C_SUDAT : NATURAL := C_LOW - C_HDDAT;
  CONSTANT C_HIGH  : NATURAL := cyc(T_HIGH_NS)  - C_LAT;  -- counted after SCL seen high
  CONSTANT C_SUSTA : NATURAL := cyc(T_SUSTA_NS) - C_LAT;  -- counted after SCL seen high
  CONSTANT C_SUSTO : NATURAL := cyc(T_SUSTO_NS) - C_LAT;  -- counted after SCL seen high
  CONSTANT C_HDSTA : NATURAL := cyc(T_HDSTA_NS);
  CONSTANT C_BUF   : NATURAL := cyc(T_BUF_NS);            -- counted after SDA seen high
  CONSTANT C_SMPL  : NATURAL := C_HIGH / 2;               -- SDA sample point in tHIGH
  CONSTANT C_MAX   : NATURAL := cyc(5300);
  CONSTANT C_US    : NATURAL := cyc(1000);                -- clocks per microsecond

  ------------------------------------------------------------------------------
  TYPE state_t IS (ST_IDLE, ST_BUSCHK, ST_START_HOLD,
                   ST_LOW1, ST_LOW2, ST_RISE, ST_HIGH,
                   ST_WAIT_WD, ST_WAIT_RD,
                   ST_SR_LOW1, ST_SR_LOW2, ST_SR_RISE, ST_SR_SETUP,
                   ST_STOP_LOW1, ST_STOP_LOW2, ST_STOP_RISE, ST_STOP_SETUP,
                   ST_STOP_REL, ST_BUF, ST_DRAIN,
                   ST_REC_LOW, ST_REC_RISE, ST_REC_HIGH);
  TYPE phase_t IS (PH_ADDR1, PH_ADDR2, PH_WR, PH_RD);

  SIGNAL state     : state_t;
  SIGNAL phase     : phase_t;
  SIGNAL timer     : INTEGER RANGE 0 TO C_MAX;
  SIGNAL bit_idx   : INTEGER RANGE 0 TO 8;
  SIGNAL shreg     : STD_LOGIC_VECTOR(7 DOWNTO 0);
  SIGNAL rx_ack    : STD_LOGIC;                       -- '0' = ACK received
  SIGNAL a_rw      : STD_LOGIC;                       -- R/W bit of current addr byte

  SIGNAL c_addr    : STD_LOGIC_VECTOR(9 DOWNTO 0);    -- latched command
  SIGNAL c_ten     : STD_LOGIC;
  SIGNAL wcnt      : INTEGER RANGE 0 TO 255;          -- write bytes left
  SIGNAL rcnt      : INTEGER RANGE 0 TO 255;          -- read bytes left
  SIGNAL act       : STD_LOGIC;                       -- a command is in progress
  SIGNAL in_rec    : STD_LOGIC;                       -- bus clear in progress
  SIGNAL rec_cnt   : INTEGER RANGE 0 TO 8;

  SIGNAL pre       : INTEGER RANGE 0 TO C_US - 1;     -- 1 us prescaler
  SIGNAL us_tick   : STD_LOGIC;
  SIGNAL tmo       : INTEGER RANGE 0 TO tmo_us;       -- us spent in a wait state

  SIGNAL scl_oe    : STD_LOGIC;                       -- '1' = pull SCL low
  SIGNAL sda_oe    : STD_LOGIC;                       -- '1' = pull SDA low
  SIGNAL cmd_rdy_r : STD_LOGIC;
  SIGNAL wd_rdy_r  : STD_LOGIC;
  SIGNAL rd_vld_r  : STD_LOGIC;
  SIGNAL rd_dat_r  : STD_LOGIC_VECTOR(7 DOWNTO 0);
  SIGNAL done_r    : STD_LOGIC;
  SIGNAL status_r  : STD_LOGIC_VECTOR(1 DOWNTO 0);

  -- input conditioning
  SIGNAL scl_s1, scl_s2, scl_f : STD_LOGIC;
  SIGNAL sda_s1, sda_s2, sda_f : STD_LOGIC;
  SIGNAL scl_fc, sda_fc        : INTEGER RANGE 0 TO C_FILT;

BEGIN

  -- elaboration-time checks
  ASSERT (bus_clk = 100_000 OR bus_clk = 400_000)
    REPORT "i2c_master: bus_clk must be 100_000 or 400_000" SEVERITY FAILURE;
  ASSERT (input_clk >= 10_000_000 AND input_clk <= 400_000_000)
    REPORT "i2c_master: input_clk must be 10..400 MHz" SEVERITY FAILURE;
  ASSERT (tmo_us >= 10)
    REPORT "i2c_master: tmo_us must be >= 10" SEVERITY FAILURE;

  ------------------------------------------------------------------------------
  -- SCL / SDA input synchronizer and spike filter
  ------------------------------------------------------------------------------
  PROCESS(clk, reset_n)
  BEGIN
    IF reset_n = '0' THEN
      scl_s1 <= '1'; scl_s2 <= '1'; scl_f <= '1'; scl_fc <= 0;
      sda_s1 <= '1'; sda_s2 <= '1'; sda_f <= '1'; sda_fc <= 0;
    ELSIF rising_edge(clk) THEN
      scl_s1 <= To_X01(scl); scl_s2 <= scl_s1;
      sda_s1 <= To_X01(sda); sda_s2 <= sda_s1;
      IF scl_s2 /= scl_f THEN
        IF scl_fc = C_FILT-1 THEN scl_f <= scl_s2; scl_fc <= 0;
        ELSE scl_fc <= scl_fc + 1; END IF;
      ELSE
        scl_fc <= 0;
      END IF;
      IF sda_s2 /= sda_f THEN
        IF sda_fc = C_FILT-1 THEN sda_f <= sda_s2; sda_fc <= 0;
        ELSE sda_fc <= sda_fc + 1; END IF;
      ELSE
        sda_fc <= 0;
      END IF;
    END IF;
  END PROCESS;

  ------------------------------------------------------------------------------
  -- main FSM
  ------------------------------------------------------------------------------
  PROCESS(clk, reset_n)

    -- first address byte of a START / repeated START
    --   rd = R/W bit wanted, sr = TRUE after Sr (10-bit short form allowed)
    PROCEDURE load_addr(rd : STD_LOGIC; sr : BOOLEAN) IS
    BEGIN
      phase <= PH_ADDR1;
      IF c_ten = '0' THEN
        shreg <= c_addr(6 DOWNTO 0) & rd;
        a_rw  <= rd;
      ELSIF sr AND rd = '1' THEN                  -- Sr + 11110xx R
        shreg <= "11110" & c_addr(9 DOWNTO 8) & '1';
        a_rw  <= '1';
      ELSE                                        -- 11110xx W (+ addr(7:0))
        shreg <= "11110" & c_addr(9 DOWNTO 8) & '0';
        a_rw  <= '0';
      END IF;
    END PROCEDURE;

    -- after an acknowledged write-direction byte (SCL is LOW)
    PROCEDURE next_step IS
    BEGIN
      IF wcnt /= 0 THEN                           -- next write byte
        phase    <= PH_WR;
        wd_rdy_r <= '1';
        state    <= ST_WAIT_WD;
      ELSIF rcnt /= 0 THEN                        -- turn around: Sr + addr R
        load_addr('1', TRUE);
        state <= ST_SR_LOW1;
      ELSE
        state <= ST_STOP_LOW1;
      END IF;
    END PROCEDURE;

    -- hand a received byte to the user, then ACK (more to come) / NACK
    PROCEDURE deliver_rd IS
    BEGIN
      rd_dat_r <= shreg;
      rd_vld_r <= '1';
      IF rcnt > 1 THEN
        sda_oe <= '1';                            -- ACK
      ELSE
        sda_oe <= '0';                            -- NACK on last byte
      END IF;
      rcnt  <= rcnt - 1;
      timer <= C_SUDAT - 1;
      state <= ST_LOW2;
    END PROCEDURE;

    -- bus clear (UM10204 3.1.16); a second call while clearing = give up
    PROCEDURE start_rec IS
    BEGIN
      wd_rdy_r <= '0';
      IF in_rec = '1' THEN
        scl_oe   <= '0';
        sda_oe   <= '0';
        status_r <= S_BUS_STUCK;
        timer    <= C_BUF - 1;
        state    <= ST_BUF;
      ELSE
        in_rec   <= '1';
        IF status_r = S_OK THEN
          status_r <= S_TIMEOUT;
        END IF;
        sda_oe   <= '0';
        scl_oe   <= '1';
        rec_cnt  <= 8;                            -- 9 clock pulses
        timer    <= C_LOW - 1;
        state    <= ST_REC_LOW;
      END IF;
    END PROCEDURE;

    VARIABLE waiting : BOOLEAN;
    VARIABLE tmo_hit : BOOLEAN;

  BEGIN
    IF reset_n = '0' THEN
      state     <= ST_BUF;                 -- wait tBUF after reset
      timer     <= C_BUF - 1;
      phase     <= PH_ADDR1;
      bit_idx   <= 0;
      shreg     <= (OTHERS => '1');
      rx_ack    <= '1';
      a_rw      <= '0';
      c_addr    <= (OTHERS => '0');
      c_ten     <= '0';
      wcnt      <= 0;
      rcnt      <= 0;
      act       <= '0';
      in_rec    <= '0';
      rec_cnt   <= 0;
      pre       <= 0;
      us_tick   <= '0';
      tmo       <= 0;
      scl_oe    <= '0';
      sda_oe    <= '0';
      cmd_rdy_r <= '0';
      wd_rdy_r  <= '0';
      rd_vld_r  <= '0';
      rd_dat_r  <= (OTHERS => '0');
      done_r    <= '0';
      status_r  <= S_OK;

    ELSIF rising_edge(clk) THEN

      ---------------------------------------------------------- defaults ----
      done_r <= '0';
      IF timer /= 0 THEN
        timer <= timer - 1;
      END IF;
      IF rd_vld_r = '1' AND rd_ready = '1' THEN
        rd_vld_r <= '0';                    -- read byte taken by the user
      END IF;

      ------------------------------------------------- timeout supervisor ----
      IF pre = 0 THEN
        pre <= C_US - 1;  us_tick <= '1';
      ELSE
        pre <= pre - 1;   us_tick <= '0';
      END IF;

      CASE state IS
        WHEN ST_BUSCHK | ST_RISE | ST_SR_RISE | ST_STOP_RISE | ST_STOP_REL |
             ST_WAIT_WD | ST_WAIT_RD | ST_DRAIN | ST_REC_RISE =>
          waiting := TRUE;
        WHEN OTHERS =>
          waiting := FALSE;
      END CASE;

      IF NOT waiting THEN
        tmo <= 0;
      ELSIF us_tick = '1' AND tmo /= tmo_us THEN
        tmo <= tmo + 1;
      END IF;
      tmo_hit := waiting AND (tmo = tmo_us);

      CASE state IS

        ------------------------------------------------------------ idle ----
        WHEN ST_IDLE =>
          cmd_rdy_r <= '1';
          IF cmd_valid = '1' AND cmd_rdy_r = '1' THEN
            cmd_rdy_r <= '0';
            c_addr    <= cmd_addr;
            c_ten     <= cmd_ten;
            wcnt      <= to_integer(UNSIGNED(cmd_wr_len));
            rcnt      <= to_integer(UNSIGNED(cmd_rd_len));
            status_r  <= S_OK;
            act       <= '1';
            state     <= ST_BUSCHK;
          END IF;

        WHEN ST_BUSCHK =>                    -- bus must be free (timeout: clear)
          IF scl_f = '1' AND sda_f = '1' THEN
            IF wcnt = 0 AND rcnt /= 0 THEN
              load_addr('1', FALSE);         -- read only (10-bit: W first)
            ELSE
              load_addr('0', FALSE);
            END IF;
            sda_oe <= '1';                   -- START: SDA low while SCL high
            timer  <= C_HDSTA - 1;
            state  <= ST_START_HOLD;
          ELSIF tmo_hit THEN
            start_rec;
          END IF;

        WHEN ST_START_HOLD =>                -- tHD;STA
          IF timer = 0 THEN
            scl_oe  <= '1';
            bit_idx <= 0;
            timer   <= C_HDDAT - 1;
            state   <= ST_LOW1;
          END IF;

        ------------------------------------------------------- bit cycle ----
        WHEN ST_LOW1 =>                      -- SCL low, tHD;DAT
          IF timer = 0 THEN
            IF bit_idx < 8 THEN
              IF phase = PH_RD THEN
                sda_oe <= '0';               -- release for slave data
              ELSE
                sda_oe <= NOT shreg(7);
              END IF;
              timer <= C_SUDAT - 1;
              state <= ST_LOW2;
            ELSIF phase /= PH_RD THEN
              sda_oe <= '0';                 -- release for slave ACK
              timer  <= C_SUDAT - 1;
              state  <= ST_LOW2;
            ELSIF rd_vld_r = '0' OR rd_ready = '1' THEN
              deliver_rd;                    -- master ACK / NACK slot
            ELSE
              state <= ST_WAIT_RD;           -- user busy: hold SCL low
            END IF;
          END IF;

        WHEN ST_LOW2 =>                      -- tSU;DAT
          IF timer = 0 THEN
            scl_oe <= '0';
            state  <= ST_RISE;
          END IF;

        WHEN ST_RISE =>                      -- wait for SCL high (stretching)
          IF scl_f = '1' THEN
            timer <= C_HIGH - 1;
            state <= ST_HIGH;
          ELSIF tmo_hit THEN
            start_rec;                       -- slave holds SCL too long
          END IF;

        WHEN ST_HIGH =>                      -- tHIGH
          IF timer = C_SMPL THEN             -- sample SDA in the middle
            IF bit_idx < 8 THEN
              IF phase = PH_RD THEN
                shreg <= shreg(6 DOWNTO 0) & sda_f;
              END IF;
            ELSIF phase /= PH_RD THEN
              rx_ack <= sda_f;
            END IF;
          END IF;

          IF timer = 0 THEN
            scl_oe <= '1';
            timer  <= C_HDDAT - 1;
            state  <= ST_LOW1;
            IF bit_idx < 8 THEN
              IF phase /= PH_RD THEN
                shreg <= shreg(6 DOWNTO 0) & '0';
              END IF;
              bit_idx <= bit_idx + 1;
            ELSE
              bit_idx <= 0;
              ------------------------------------------- byte finished -----
              CASE phase IS
                WHEN PH_ADDR1 =>
                  IF rx_ack = '1' THEN
                    status_r <= S_NACK;  state <= ST_STOP_LOW1;
                  ELSIF a_rw = '1' THEN
                    phase <= PH_RD;                      -- read bytes follow
                  ELSIF c_ten = '1' THEN
                    phase <= PH_ADDR2;                   -- 10-bit: addr(7:0)
                    shreg <= c_addr(7 DOWNTO 0);
                  ELSE
                    next_step;
                  END IF;

                WHEN PH_ADDR2 | PH_WR =>
                  IF rx_ack = '1' THEN
                    status_r <= S_NACK;  state <= ST_STOP_LOW1;
                  ELSE
                    next_step;
                  END IF;

                WHEN PH_RD =>
                  IF rcnt = 0 THEN
                    state <= ST_STOP_LOW1;               -- last byte NACKed
                  END IF;
              END CASE;
            END IF;
          END IF;

        ----------------------------------------------- stream back-pressure --
        WHEN ST_WAIT_WD =>                   -- SCL held low until wd_data
          IF wd_valid = '1' THEN
            shreg    <= wd_data;
            wd_rdy_r <= '0';
            wcnt     <= wcnt - 1;
            state    <= ST_LOW1;
          ELSIF tmo_hit THEN
            wd_rdy_r <= '0';
            status_r <= S_TIMEOUT;
            state    <= ST_STOP_LOW1;
          END IF;

        WHEN ST_WAIT_RD =>                   -- SCL held low until rd_data taken
          IF rd_vld_r = '0' OR rd_ready = '1' THEN
            deliver_rd;
          ELSIF tmo_hit THEN
            status_r <= S_TIMEOUT;
            state    <= ST_STOP_LOW1;
          END IF;

        ------------------------------------------------- repeated START ----
        WHEN ST_SR_LOW1 =>
          IF timer = 0 THEN
            sda_oe <= '0';                   -- SDA high while SCL low
            timer  <= C_SUDAT - 1;
            state  <= ST_SR_LOW2;
          END IF;

        WHEN ST_SR_LOW2 =>
          IF timer = 0 THEN
            scl_oe <= '0';
            state  <= ST_SR_RISE;
          END IF;

        WHEN ST_SR_RISE =>
          IF scl_f = '1' THEN
            timer <= C_SUSTA - 1;
            state <= ST_SR_SETUP;
          ELSIF tmo_hit THEN
            start_rec;
          END IF;

        WHEN ST_SR_SETUP =>                  -- tSU;STA
          IF timer = 0 THEN
            sda_oe <= '1';                   -- Sr
            timer  <= C_HDSTA - 1;
            state  <= ST_START_HOLD;
          END IF;

        ----------------------------------------------------------- STOP ----
        WHEN ST_STOP_LOW1 =>
          IF timer = 0 THEN
            sda_oe <= '1';                   -- SDA low while SCL low
            timer  <= C_SUDAT - 1;
            state  <= ST_STOP_LOW2;
          END IF;

        WHEN ST_STOP_LOW2 =>
          IF timer = 0 THEN
            scl_oe <= '0';
            state  <= ST_STOP_RISE;
          END IF;

        WHEN ST_STOP_RISE =>
          IF scl_f = '1' THEN
            timer <= C_SUSTO - 1;
            state <= ST_STOP_SETUP;
          ELSIF tmo_hit THEN
            start_rec;
          END IF;

        WHEN ST_STOP_SETUP =>                -- tSU;STO
          IF timer = 0 THEN
            sda_oe <= '0';                   -- STOP
            state  <= ST_STOP_REL;
          END IF;

        WHEN ST_STOP_REL =>                  -- wait SDA really high
          IF sda_f = '1' THEN
            timer <= C_BUF - 1;
            state <= ST_BUF;
          ELSIF tmo_hit THEN
            start_rec;                       -- SDA held low by a slave
          END IF;

        WHEN ST_BUF =>                       -- tBUF
          IF timer = 0 THEN
            state <= ST_DRAIN;
          END IF;

        WHEN ST_DRAIN =>                     -- last read byte must be taken
          IF rd_vld_r = '0' OR rd_ready = '1' OR tmo_hit THEN
            IF rd_vld_r = '1' AND rd_ready = '0' THEN
              rd_vld_r <= '0';               -- timeout: drop it
              status_r <= S_TIMEOUT;
            END IF;
            done_r <= act;                   -- no done after reset
            act    <= '0';
            in_rec <= '0';
            state  <= ST_IDLE;
          END IF;

        ---------------------------------------- bus clear (UM10204 3.1.16) --
        WHEN ST_REC_LOW =>
          IF timer = 0 THEN
            scl_oe <= '0';
            state  <= ST_REC_RISE;
          END IF;

        WHEN ST_REC_RISE =>
          IF scl_f = '1' THEN
            timer <= C_HIGH - 1;
            state <= ST_REC_HIGH;
          ELSIF tmo_hit THEN
            start_rec;                       -- in_rec = '1' -> BUS_STUCK
          END IF;

        WHEN ST_REC_HIGH =>
          IF timer = 0 THEN
            IF sda_f = '1' THEN              -- SDA released: send STOP
              scl_oe <= '1';
              timer  <= C_HDDAT - 1;
              state  <= ST_STOP_LOW1;
            ELSIF rec_cnt = 0 THEN
              start_rec;                     -- 9 pulses did not help
            ELSE
              rec_cnt <= rec_cnt - 1;
              scl_oe  <= '1';
              timer   <= C_LOW - 1;
              state   <= ST_REC_LOW;
            END IF;
          END IF;

      END CASE;
    END IF;
  END PROCESS;

  ------------------------------------------------------------------------------
  -- outputs (open drain)
  ------------------------------------------------------------------------------
  scl       <= '0' WHEN scl_oe = '1' ELSE 'Z';
  sda       <= '0' WHEN sda_oe = '1' ELSE 'Z';
  cmd_ready <= cmd_rdy_r;
  wd_ready  <= wd_rdy_r;
  rd_valid  <= rd_vld_r;
  rd_data   <= rd_dat_r;
  done      <= done_r;
  status    <= status_r;

END rtl;
