// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IReputationSystem {
    function updateReputation(address user, bool correct) external;
    function getReputation(address user) external view returns (uint256);
}

contract WorldCupBetting is ReentrancyGuard, Ownable {

    enum MarketStatus { Open, Closed, Resolved, Cancelled }

    struct Market {
        string question;
        string description;
        string[] outcomes;
        uint256 resolutionTime;
        uint256 totalVolume;
        uint256 winningOutcome;
        address arbitrator;
        address creator;
        address token;            // address(0) -> native ETH
        uint64  createdAt;
        MarketStatus status;
    }

    struct Bet {
        address bettor;
        uint64  marketId;
        uint32  outcomeIndex;
        uint128 amount;
        uint128 shares;
        uint64  timestamp;
        bool    claimed;
    }

    // 2% protocol fee on the winning payout, expressed in bps.
    uint256 private constant FEE_BPS   = 200;
    uint256 private constant BPS_DENOM = 10_000;

    // First bet on an empty outcome gets amount*100 shares.
    uint256 private constant SHARE_SEED = 100;

    uint256 private constant MIN_OUTCOMES = 2;
    uint256 private constant MAX_OUTCOMES = 10;

    IReputationSystem public reputationSystem;
    uint256 public marketCount;
    uint256 public betCount;

    mapping(uint256 => Market) private _markets;
    mapping(uint256 => Bet)    private _bets;

    mapping(uint256 => mapping(uint256 => uint256)) private _pool;
    mapping(uint256 => mapping(uint256 => uint256)) private _shares;

    mapping(address => uint256[]) private _userBetIds;
    mapping(uint256 => uint256[]) private _marketBetIds;

    // betId -> price (0 == not listed)
    mapping(uint256 => uint256) public listingPrice;

    mapping(address => uint256) private _collectedFees;

    event MarketCreated(uint256 indexed marketId, address indexed creator, string question);
    event BetPlaced(
        uint256 indexed betId,
        uint256 indexed marketId,
        address indexed bettor,
        uint256 outcomeIndex,
        uint256 amount,
        uint256 shares
    );
    event MarketResolved(uint256 indexed marketId, uint256 winningOutcome);
    event WinningsClaimed(uint256 indexed betId, address indexed to, uint256 payout, bool won);

    event PositionListed(uint256 indexed betId, address indexed seller, uint256 price);
    event PositionUnlisted(uint256 indexed betId);
    event PositionSold(uint256 indexed betId, address indexed from, address indexed to, uint256 price);

    event FeesWithdrawn(address indexed token, address indexed to, uint256 amount);

    constructor(address _reputationSystem) Ownable(msg.sender) {
        require(_reputationSystem != address(0), "rep=0");
        reputationSystem = IReputationSystem(_reputationSystem);
    }

    // --- markets ---

    function createMarket(
        string memory _question,
        string memory _description,
        string[] memory _outcomes,
        uint256 _resolutionTime,
        address _arbitrator,
        address _token
    ) external returns (uint256) {
        require(_outcomes.length >= MIN_OUTCOMES && _outcomes.length <= MAX_OUTCOMES, "Bad outcome count");
        require(_arbitrator != address(0), "Arbitrator=0");
        require(_resolutionTime > block.timestamp, "Resolution in past");

        unchecked { marketCount += 1; }
        uint256 id = marketCount;

        Market storage m = _markets[id];
        m.question       = _question;
        m.description    = _description;
        m.outcomes       = _outcomes;
        m.resolutionTime = _resolutionTime;
        m.arbitrator     = _arbitrator;
        m.creator        = msg.sender;
        m.token          = _token;
        m.createdAt      = uint64(block.timestamp);
        m.status         = MarketStatus.Open;

        emit MarketCreated(id, msg.sender, _question);
        return id;
    }

    function resolveMarket(uint256 _marketId, uint256 _winningOutcome) external {
        Market storage m = _markets[_marketId];

        require(msg.sender == m.arbitrator, "Only arbitrator");
        require(m.status == MarketStatus.Open, "Already resolved");
        require(block.timestamp >= m.resolutionTime, "Too early");
        require(_winningOutcome < m.outcomes.length, "Bad outcome");

        m.status = MarketStatus.Resolved;
        m.winningOutcome = _winningOutcome;

        emit MarketResolved(_marketId, _winningOutcome);
    }

    // --- betting ---

    function placeBet(
        uint256 _marketId,
        uint256 _outcomeIndex,
        uint256 _amount,
        uint256 _minShares
    ) external payable nonReentrant returns (uint256) {
        Market storage m = _markets[_marketId];

        require(m.status == MarketStatus.Open, "Market not open");
        require(block.timestamp < m.resolutionTime, "Market closed");
        require(_outcomeIndex < m.outcomes.length, "Bad outcome");
        require(_amount > 0, "Amount=0");

        // price quote first so a slippage revert doesn't move funds
        uint256 sh = calculateShares(_marketId, _outcomeIndex, _amount);
        require(sh >= _minShares, "Slippage exceeded");

        _pull(m.token, _amount);

        unchecked { betCount += 1; }
        uint256 betId = betCount;

        _bets[betId] = Bet({
            bettor:       msg.sender,
            marketId:     uint64(_marketId),
            outcomeIndex: uint32(_outcomeIndex),
            amount:       uint128(_amount),
            shares:       uint128(sh),
            timestamp:    uint64(block.timestamp),
            claimed:      false
        });

        _pool[_marketId][_outcomeIndex]   += _amount;
        _shares[_marketId][_outcomeIndex] += sh;
        m.totalVolume += _amount;

        _userBetIds[msg.sender].push(betId);
        _marketBetIds[_marketId].push(betId);

        emit BetPlaced(betId, _marketId, msg.sender, _outcomeIndex, _amount, sh);
        return betId;
    }

    function claimWinnings(uint256 _betId) external nonReentrant {
        Bet storage b = _bets[_betId];
        require(b.bettor != address(0), "Unknown bet");
        require(msg.sender == b.bettor, "Not owner");
        require(!b.claimed, "Already claimed");

        Market storage m = _markets[b.marketId];
        require(m.status == MarketStatus.Resolved, "Not resolved");

        b.claimed = true;

        bool won = (b.outcomeIndex == m.winningOutcome);

        if (won) {
            uint256 totalShares = _shares[b.marketId][m.winningOutcome];
            uint256 totalPool   = getTotalPool(b.marketId);

            uint256 gross = (uint256(b.shares) * totalPool) / totalShares;
            uint256 fee   = (gross * FEE_BPS) / BPS_DENOM;
            uint256 net   = gross - fee;

            _collectedFees[m.token] += fee;
            _push(m.token, msg.sender, net);

            emit WinningsClaimed(_betId, msg.sender, net, true);
        } else {
            emit WinningsClaimed(_betId, msg.sender, 0, false);
        }

        reputationSystem.updateReputation(msg.sender, won);
    }

    // --- secondary market ---

    function listPosition(uint256 _betId, uint256 _price) external {
        require(_price > 0, "Price=0");

        Bet storage b = _bets[_betId];
        require(msg.sender == b.bettor, "Not owner");
        require(!b.claimed, "Already claimed");
        require(_markets[b.marketId].status == MarketStatus.Open, "Market not open");

        listingPrice[_betId] = _price;
        emit PositionListed(_betId, msg.sender, _price);
    }

    function cancelListing(uint256 _betId) external {
        Bet storage b = _bets[_betId];
        require(msg.sender == b.bettor, "Not owner");
        require(listingPrice[_betId] != 0, "Not listed");

        listingPrice[_betId] = 0;
        emit PositionUnlisted(_betId);
    }

    function buyPosition(uint256 _betId) external payable nonReentrant {
        uint256 price = listingPrice[_betId];
        require(price != 0, "Not listed");

        Bet storage b = _bets[_betId];
        require(!b.claimed, "Already claimed");

        Market storage m = _markets[b.marketId];
        require(m.status == MarketStatus.Open, "Market not open");

        address seller = b.bettor;
        require(seller != msg.sender, "Self-buy");

        // CEI: flip ownership before any external call
        b.bettor = msg.sender;
        listingPrice[_betId] = 0;
        _userBetIds[msg.sender].push(_betId);

        if (m.token == address(0)) {
            require(msg.value >= price, "Insufficient ETH");
            _send(seller, price);
            uint256 excess = msg.value - price;
            if (excess > 0) _send(msg.sender, excess);
        } else {
            require(msg.value == 0, "No ETH for ERC20");
            require(
                IERC20(m.token).transferFrom(msg.sender, seller, price),
                "ERC20 transferFrom failed"
            );
        }

        emit PositionSold(_betId, seller, msg.sender, price);
    }

    // --- fees ---

    function withdrawFees(address _token) external onlyOwner nonReentrant {
        uint256 amount = _collectedFees[_token];
        require(amount > 0, "No fees");

        _collectedFees[_token] = 0;
        _push(_token, owner(), amount);

        emit FeesWithdrawn(_token, owner(), amount);
    }

    function getAvailableFees(address _token) external view returns (uint256) {
        return _collectedFees[_token];
    }

    // --- views ---

    function calculateShares(uint256 _marketId, uint256 _outcomeIndex, uint256 _amount)
        public
        view
        returns (uint256)
    {
        uint256 here = _pool[_marketId][_outcomeIndex];
        if (here == 0) return _amount * SHARE_SEED;

        uint256 total = getTotalPool(_marketId);
        uint256 next  = here + _amount;
        return (_amount * SHARE_SEED * total) / (next * here);
    }

    function getPrice(uint256 _marketId, uint256 _outcomeIndex) public view returns (uint256) {
        uint256 total = getTotalPool(_marketId);
        if (total == 0) return 50;
        return (_pool[_marketId][_outcomeIndex] * 100) / total;
    }

    function getTotalPool(uint256 _marketId) public view returns (uint256 total) {
        uint256 n = _markets[_marketId].outcomes.length;
        for (uint256 i = 0; i < n; ) {
            total += _pool[_marketId][i];
            unchecked { ++i; }
        }
    }

    function getUserBets(address _user) external view returns (uint256[] memory) {
        return _userBetIds[_user];
    }

    function getMarketBets(uint256 _marketId) external view returns (uint256[] memory) {
        return _marketBetIds[_marketId];
    }

    function getMarket(uint256 _marketId)
        external
        view
        returns (
            uint256 id,
            string memory question,
            string memory description,
            string[] memory outcomes,
            uint256 resolutionTime,
            address arbitrator,
            address creator,
            MarketStatus status,
            uint256 totalVolume,
            address tokenAddress
        )
    {
        Market storage m = _markets[_marketId];
        return (
            _marketId,
            m.question,
            m.description,
            m.outcomes,
            m.resolutionTime,
            m.arbitrator,
            m.creator,
            m.status,
            m.totalVolume,
            m.token
        );
    }

    // --- internals ---

    function _pull(address token, uint256 amount) private {
        if (token == address(0)) {
            require(msg.value == amount, "Bad msg.value");
        } else {
            require(msg.value == 0, "No ETH for ERC20");
            require(
                IERC20(token).transferFrom(msg.sender, address(this), amount),
                "ERC20 transferFrom failed"
            );
        }
    }

    function _push(address token, address to, uint256 amount) private {
        if (amount == 0) return;
        if (token == address(0)) {
            _send(to, amount);
        } else {
            require(IERC20(token).transfer(to, amount), "ERC20 transfer failed");
        }
    }

    function _send(address to, uint256 amount) private {
        (bool ok, ) = payable(to).call{value: amount}("");
        require(ok, "ETH send failed");
    }
}
