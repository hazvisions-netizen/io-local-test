//! Reads a plan and says whether it may be carried out. Exit 0: it may. 1: refused. 2: not a plan.
//!
//! ```text
//! stage 5
//! approve nor 0x188020 0x188040 owner, 2026-12-29: one PEND write     (from, to, words)
//! erase nor 0xD00000 0x40000                                          (at, size)
//! program nor 0xD00000 0x200
//! erase nand 465                                                      (block)
//! program nand 29760                                                  (page)
//! ```
use recovery_plan::{Approval, Place, Step, check};
use std::process::ExitCode;

fn number(text: Option<&str>) -> Option<u32> {
    let text = text?;
    text.strip_prefix("0x").map_or_else(|| text.parse().ok(), |hex| u32::from_str_radix(hex, 16).ok())
}

enum Line<'a> {
    Stage(u8),
    Approve(Approval<'a>),
    Step(Step),
}

fn read(line: &str) -> Option<Line<'_>> {
    let mut words = line.split_whitespace();
    let what = (words.next()?, words.next()?);
    let line = match what {
        ("stage", n) => Line::Stage(n.parse().ok()?),
        ("approve", chip) => {
            let (from, to) = (number(words.next())?, number(words.next())?);
            let place = match chip {
                "nor" => Place::Nor(from, to),
                "nand" => Place::Nand(from, to),
                _ => return None,
            };
            let said = line.splitn(5, char::is_whitespace).nth(4).unwrap_or("");
            return Some(Line::Approve(Approval { place, words: said }));
        }
        ("erase", "nor") => Line::Step(Step::NorErase { at: number(words.next())?, size: number(words.next())? }),
        ("program", "nor") => Line::Step(Step::NorProgram { at: number(words.next())?, size: number(words.next())? }),
        ("erase", "nand") => Line::Step(Step::NandErase { block: number(words.next())? }),
        ("program", "nand") => Line::Step(Step::NandProgram { page: number(words.next())? }),
        _ => return None,
    };
    words.next().is_none().then_some(line)
}

fn main() -> ExitCode {
    let path = std::env::args().nth(1).expect("recovery-plan plan.txt");
    let text = std::fs::read_to_string(&path).expect("plan");
    let (mut stage, mut approvals, mut steps, mut at) = (None, Vec::new(), Vec::new(), Vec::new());
    for (n, line) in text.lines().enumerate().filter(|(_, l)| !l.trim().is_empty() && !l.starts_with('#')) {
        match read(line) {
            Some(Line::Stage(number)) if stage.is_none() => stage = Some(number),
            Some(Line::Approve(approval)) => approvals.push(approval),
            Some(Line::Step(step)) => {
                steps.push(step);
                at.push(n + 1);
            }
            _ => {
                println!("line {}: cannot read {line:?}", n + 1);
                return ExitCode::from(2);
            }
        }
    }
    let Some(stage) = stage else {
        println!("no stage");
        return ExitCode::from(2);
    };
    match check(stage, &approvals, steps.iter().copied()) {
        Ok(()) => {
            println!("may be carried out: stage {stage}, {} steps, {} approvals", steps.len(), approvals.len());
            ExitCode::SUCCESS
        }
        Err((step, why)) => {
            println!("REFUSED{}: {why:x?}", step.map_or(String::new(), |n| format!(", line {}, {:x?}", at[n], steps[n])));
            ExitCode::from(1)
        }
    }
}
