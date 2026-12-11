#!/bin/bash

#Hernán De León

NUMARGS=$#
DRY_RUN=0
ARGS=()
for arg in "$@"; do
    if [[ "$arg" = "--dry-run" ]]; then DRY_RUN=1; else ARGS+=("$arg"); fi
done
OPTION="${ARGS[0]}"
# Device root, overridable only so the reduce flow can be tested without real disks.
DEVROOT="${LVM_DEV_ROOT:-/dev}"

VOLUMEGROUP="0"
FREEVG="0"

#Colors
red=$'\e[1;31m'
grn=$'\e[1;32m'
yel=$'\e[1;33m'
blu=$'\e[1;34m'
mag=$'\e[1;35m'
cyn=$'\e[1;36m'
end=$'\e[0m'


# ---------------------------------------------------------------- helpers
fail(){
    printf '%s%s%s\n' "$red" "$*" "$end" >&2
    exit 1
}

# Run a command, or only print it when --dry-run is active.
run(){
    if [[ "$DRY_RUN" = "1" ]]; then
        printf '%s[dry-run]%s %s\n' "$yel" "$end" "$*"
        return 0
    fi
    "$@"
}

# 10, 10g, 512M -> only digits followed by m/M/g/G
valid_size(){ [[ "$1" =~ ^[0-9]+[mMgG]$ ]]; }

to_mib(){
    local n="${1%[mMgG]}" unit="${1: -1}"
    case "$unit" in
        g|G) echo $(( n * 1024 )) ;;
        *)   echo "$n" ;;
    esac
}

# ---------------------------------------------------------------- reduce
reduce_swap(){
    local uuid
    printf '\n%s SWAP holds no data: it will be turned off, shrunk and re-created. %s\n' "$yel" "$end"
    uuid=$(blkid -s UUID -o value "$DEV")
    are_you_sure
    run swapoff "$DEV" || fail "swapoff failed, nothing was changed."
    run lvreduce --yes -L "$NEWSIZE" "$DEV" || fail "lvreduce failed. $DEV is still OFF, run: swapon $DEV"
    # keep the old UUID so /etc/fstab entries that use it keep working
    run mkswap -U "$uuid" "$DEV"
    run swapon "$DEV"
}

reduce_ext4(){
    local mountpoint used_mib new_mib cur_mib min_mib
    mountpoint=$(findmnt -rn -S "$DEV" -o TARGET | head -n1)
    [[ -n "$mountpoint" ]] || fail "$DEV is not mounted. Mount it first: the used space is needed to size the reduction safely."

    used_mib=$(df -BM --output=used "$mountpoint" | tail -n1 | tr -dc '0-9')
    new_mib=$(to_mib "$NEWSIZE")
    cur_mib=$(lvs --noheadings --units m --nosuffix -o lv_size "$DEV" | tr -d ' ' | cut -d. -f1)
    # never go below used space + 10% + 64 MiB
    min_mib=$(( used_mib + used_mib / 10 + 64 ))

    (( new_mib < cur_mib )) || fail "The new size (${new_mib}M) must be smaller than the current one (${cur_mib}M). Use --lvextend to grow."
    (( new_mib >= min_mib )) || fail "Too small: $mountpoint uses ${used_mib}M. The minimum allowed is ${min_mib}M (used + 10% + 64M)."

    printf '\n%s %s (ext4) mounted on %s: %sM used, %sM -> %sM %s\n' "$cyn" "$DEV" "$mountpoint" "$used_mib" "$cur_mib" "$new_mib" "$end"
    printf '%s Make sure you have a BACKUP. A mistake here destroys data. %s\n' "$red" "$end"
    are_you_sure

    # never kill processes: if something is using the mount, stop here
    if fuser -m "$mountpoint" >/dev/null 2>&1; then
        fuser -vm "$mountpoint"
        fail "$mountpoint is busy. Stop those processes and run again, nothing was changed."
    fi

    run umount "$mountpoint" || fail "umount failed, nothing was changed."

    # filesystem first, logical volume after. On any failure, put the mount back.
    if ! run e2fsck -f "$DEV"; then
        run mount "$DEV" "$mountpoint"
        fail "e2fsck reported problems, nothing was shrunk."
    fi
    if ! run resize2fs "$DEV" "${new_mib}M"; then
        run mount "$DEV" "$mountpoint"
        fail "resize2fs failed, the logical volume was NOT reduced."
    fi
    if ! run lvreduce --yes -L "${new_mib}M" "$DEV"; then
        run mount "$DEV" "$mountpoint"
        fail "lvreduce failed. The filesystem is smaller than the volume, which is harmless; it was re-mounted."
    fi
    run e2fsck -f "$DEV"
    run mount "$DEV" "$mountpoint" || fail "Reduced, but could not re-mount $DEV on $mountpoint."
    printf '%s Done: %s is now %sM and mounted on %s. %s\n' "$grn" "$DEV" "$new_mib" "$mountpoint" "$end"
}

LVreduce(){
    [[ "$DRY_RUN" = "1" || "$EUID" -eq 0 ]] || fail "Run as root, or add --dry-run to only preview."

    printf '\n\n%s Shrinking a logical volume destroys the data on it if the filesystem is not\n' "$red"
    printf ' reduced first. This script does it in the right order, only for ext4 and swap.\n'
    printf ' XFS cannot be shrunk at all (use xfsdump/xfsrestore onto a smaller volume). %s\n\n' "$end"
    are_you_sure

    check_vg_free_space

    printf '\n%s Available Logical Volumes inside %s: %s\n' "$cyn" "$VOLUMEGROUP" "$end"
    lvs --noheadings -o lv_name,lv_size "$VOLUMEGROUP"

    printf '\n%s Insert the LV Name: %s' "$cyn" "$end"
    read -r VOLUMENAME
    DEV="$DEVROOT/$VOLUMEGROUP/$VOLUMENAME"
    [[ -e "$DEV" ]] || fail "Logical Volume $DEV does not exist."

    FSTYPE=$(lsblk -no FSTYPE "$DEV" | head -n1)

    printf '%s Insert the FINAL size (digits followed by m or G, e.g. 500m or 10G): %s' "$cyn" "$end"
    read -r NEWSIZE
    valid_size "$NEWSIZE" || fail "Invalid size '$NEWSIZE'. Use digits followed by m or G."

    case "$FSTYPE" in
        swap) reduce_swap ;;
        ext4) reduce_ext4 ;;
        xfs)  fail "XFS cannot be shrunk. Back it up with xfsdump, create a smaller LV and restore with xfsrestore." ;;
        *)    fail "Unsupported or unknown filesystem '${FSTYPE:-none}'. Only ext4 and swap can be reduced." ;;
    esac
}


check_vg_free_space()
    {
            vgdisplay | grep 'VG Name' | awk '{print $3}'
            printf "\n $cyn Insert an existing Volume Group name from below list: $end "
            read VOLUMEGROUP
                
        #checking if VG Name is wrong
            vgdisplay | grep $VOLUMEGROUP >/dev/null 2>&1 || check_vg_free_space  
        
        # if VG Name is ok 
            FREEVG=$(vgdisplay --noheadings --columns $VOLUMEGROUP |awk '{print $7}')    
    }

## Create lvm 
LVcreate(){

    printf "\n $cyn Please select the partition type to create [ ext4 / xfs / swap ] \n "
    read -p "\n For swap you can also use the option --swapfile : $end" TYPE
    
    echo $TYPE | grep -E 'ext4|xfs|swap' || printf " $yel Please insert a valid option $end \n " 
    echo $TYPE | grep -E 'ext4|xfs|swap' || LVcreate
      
    printf "$yel The actual FREE space inside $VOLUMEGROUP is: $end "
    vgs --units m | grep $VOLUMEGROUP | awk '{print $7}'
   
    printf "\nAvailable Logical Volumes inside $VOLUMEGROUP are: \n"
    printf "LV    LSize\n"
    lvs | grep $VOLUMEGROUP | awk {'print $1 "    " $4'}
  
    printf "\n$cyn Insert the required Logical Volume Name: $end "
    read VOLUMENAME

    # if $VOLMENAME already exist in LVcreate and lvextend
        if [[ "$STEP" = "lvextend" ]]; then
        lvdisplay | grep 'LV Name' | grep $VOLUMENAME ||  printf "\n\n $yel Logical Volume to extend does not exist, please put a name from the list:  \n $end "
        
        lvdisplay | grep 'LV Name' | grep $VOLUMENAME  || LVcreate
        
        fi
           if [[ "$STEP" = "lvcreate" ]]; then
        lvdisplay | grep 'LV Name' | grep $VOLUMENAME &&
        printf "\n\n $yel Logical Volume already exist, please put another name:  \n\n\n\n $end"
        
        
        lvdisplay | grep 'LV Name' | grep $VOLUMENAME && LVcreate
        
        fi
  
  clear
  
  ###
  
    #LOGICAL VOLUME PATH = /dev/VolumeGroup/Volumename
    DEV="/dev/$VOLUMEGROUP/$VOLUMENAME"
    
    # equivale a 
     #DEVICE MAPPER LV PATH = /dev/mapper/VolumeGroup-Volumename 
    DEV_MAP="/dev/mapper/$VOLUMEGROUP-$VOLUMENAME"
    
    #PHYSICAL DEVICE PATH = /dev/mapper/VolumeGroup-Volumename 
    # PV_DEV=$(/dev/sdb1) 
  
        # for CREATE SWAP option  --createswap  
    if [[ "$TYPE" = "swap" ]]; then
        echo ""
        else
        
        printf "\n $cyn Insert the size that you want to add to the Logical Volume $VOLUMENAME \n "
        printf " $cyn Should be $FREEVG or less, use the same format, input the letter \n: 
            $blu m $end or $blu G  :$end "
            
            read NEWSIZE
            echo " newsize $NEWSIZE - freevg $FREEVG "
                
            # m as egabytes
            # G as Gigabytes   
                lvcreate -L "$NEWSIZE" --yes -n $VOLUMENAME $VOLUMEGROUP
            # printf "\n Succesful create $VOLUMENAME in $VOLUMEGROUP with $NEWSIZE \n"
    fi 
      
}

   


mountpoint(){
    
    if [[ "$STEP" = "lvreduce" ]]; then 
            are_you_sure
            mount $DEV $MOUNTPOINT >/dev/null 2>&1
        if [ $? -ne 0 ]; then
          echo "$grn Failed to mount $VOLUMENAME in $MOUNTPOINT $end"
          exit 1
        else   
           "\n $grn Logical Filesystem $VOLUMENAME has been succesfully re-mounted in $MOUNTPOINT \n $end "
        fi 
    fi 
        
   
    # for ext4 LVcreate option 
    if [[ "$TYPE" = "xfs" ]]; then
        printf "\n We are about to MOUNT this $VOLUMENAME, "
        are_you_sure
    
        printf "\n Insert a new or existing Mount Point \n "
        printf "should be an empty folder that starts and ends with / :  "
        read MOUNTPOINT 
    
        ls $MOUNTPOINT || mkdir -p $MOUNTPOINT ## only create the folder if it does not exist. 
        
            printf "\n The Volume $DEV  will be formatted as XFS and all the data inside will be lost. \n "
            are_you_sure

            mkfs.xfs $DEV &&
            mount $DEV $MOUNTPOINT >/dev/null 2>&1
        if [ $? -ne 0 ]; then
          echo "Failed to mount $VOLUMENAME in $MOUNTPOINT"
          exit 1
        fi 
    printf "\n Logical Filesystem $VOLUMENAME has been Mounted in $MOUNTPOINT \n "
    fi 
    
    
    
        # for xfs LVcreate option 
    if [[ "$TYPE" = "ext4" ]]; then
        printf "\n We are about to MOUNT this $VOLUMENAME, "
        are_you_sure
    
        printf "\n Insert a new or existing Mount Point \n "
        printf "should be an empty folder that starts and ends with / :  "
        read MOUNTPOINT 
    
        ls $MOUNTPOINT || mkdir -p $MOUNTPOINT ## only create the folder if it does not exist. 
    
        printf "\n The Volume $DEV  will be formatted as EXT4 and all the data inside will be lost!!. \n "
        are_you_sure

        mkfs.ext4 $DEV &&
        mount $DEV $MOUNTPOINT >/dev/null 2>&1
        
        if [ $? -ne 0 ]; then
          echo "Failed to mount $VOLUMENAME in $MOUNTPOINT"
          exit 1
        fi 
    printf "\n Logical Filesystem $VOLUMENAME has been Mounted in $MOUNTPOINT \n "
    fi 
    
        # for LVcreate and SWAP option  
    if [[ "$TYPE" = "swap" ]]; then
             printf "\n The Volume $DEV will be formatted as SWAP and all the data inside will be lost. \n "
            are_you_sure
            mkswap $DEV &&
            
#            echo "$DEV swap swap defaults 0 0  #added by script" >> /etc/fstab
            
            printf "\n  Old swap size \n"
            cat /proc/swaps
            
            echo ""
            #Enable the extended logical volume:
            swapon $DEV_MAP
            
            #Test that the logical volume has been extended properly:
            printf "\n\n\n  NEW swap size \n"
            cat /proc/swaps
        
    fi     
    
}


are_you_sure()
{
    y=0
  read -p "Continue? [y/n/]   (y)  " y
      
    # echo "${y,,}" #converto string to lowercase
    
        if [[ "${y,,}" != "y" ]]; then
            echo ""
            exit 1
        fi
}

############################################ MENU
menu(){
case "$OPTION" in 

  --lvcreate)
        STEP=lvcreate
    clear
    check_vg_free_space
        LVcreate
        mountpoint
    ;;
     
     
  --swapfile)
  
  # --swapfile \e[96mDEVICE \e[97mSWAPFILEPATH \e[95mSIZE\033[0m \033[0m
        
        TYPE="swap"
        clear
            check_vg_free_space
            LVcreate
            mountpoint 
            lsblk | grep $VOLUMENAME                
    ;;
     

  --vgextend)
    clear
    echo -en "\e[1m resize provided VolumeGroup with the selected space \033[0m\n"
               
    check_vg_free_space
    
    lsblk | grep part | grep -v sda
        printf "\n Please select an empty lvm device to join it into the Volume Group $VOLUMEGROUP : "
        read DEVICE   
        printf "\n Old "
        vgdisplay | grep "VG Size"
        echo ""
    vgextend $VOLUMEGROUP /dev/$DEVICE
    
    printf  "\n NEW "
        vgdisplay | grep "VG Size"
    
    ;;
    
  --lvextend)
        clear
        STEP=lvextend
    check_vg_free_space
    LVcreate
    # lvextend -l +$FREEVG $VOLUMENAME 
    
    clear 
    printf  "\n --> Old $VOLUMENAME size"
    lvdisplay $DEV | grep "LV Size"
    printf  "\n"
    lvextend -L+"$NEWSIZE" $DEV
    printf  "\n"
    resize2fs $DEV >/dev/null 2>&1
    xfs_growfs $DEV >/dev/null 2>&1
    
    printf  "\n --> NEW $VOLUMENAME size"
    lvdisplay $DEV | grep "LV Size"
    ;;
   
    --lvreduce|--reduce)
        clear
        LVreduce
    ;;

  --help)
     echo -en "\e[1mSelected option $OPTION is not valid \033[0m\n"
     menu_help
    ;;

   *)
  menu_help
   
   esac 
  }

  
## Help Menu
menu_help(){
  clear
  echo -en "\e[1mValid options are: \033[0m

 \e[94m --vgextend :\033[0m Resize Volume Group to a bigger size.
 \e[94m --lvcreate :\033[0m Create an LVM device that belongs to the provided volumegroup to an specific size.
 \e[94m --lvextend :\033[0m Resize the provided LUN to a bigger size.
 \e[94m --swapfile :\033[0m Create a swapfile from an existing Logical Volume
 \e[94m --lvreduce :\033[0m Shrink an ext4 or swap Logical Volume safely (alias --reduce). Add \e[94m--dry-run\033[0m to only preview.


\e[1m Reminder :\033[0m
 \e[92mVOLUME GROUP NAME\033[0m Name of the volumegroup associate. For Example VolGroup001, vgroot.
 \e[93mLVM NAME\033[0m Logical Volume Group name. For example root, var_log, LogicalVolume01.
 \e[94mMOUNT POINT\033[0m Mountpoint for the existing and or future mountpoint.
 \e[95mSIZE\033[0m Size for the new or existing filesystem. Value on Gigabytes
 \e[96mDEVICE\033[0m Physical device to be added. Examples should be /dev/xvdf /dev/xvdf1.
 \e[97mSWAP FILE PATH\033[0m Swap File path.

"
exit 2
}


#########BEGIN

menu
